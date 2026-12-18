import Foundation
import Testing

@testable import Cocker

// MARK: - Relevés

@Suite("Relevés de consommation")
struct StatsParsingTests {

    /// Réponse réelle de `/containers/<id>/stats?one-shot=true`, docker 29,
    /// réduite aux champs lus.
    let line = """
        {"id":"cf04789fb22d","name":"/plateforme_php","cpu_stats":{"cpu_usage":\
        {"total_usage":162844000},"online_cpus":6},"memory_stats":{"usage":991232,\
        "limit":12514787328,"stats":{"inactive_file":69632}},"networks":{"eth0":\
        {"rx_bytes":1434,"tx_bytes":126},"eth1":{"rx_bytes":1486,"tx_bytes":126}}}
        """

    @Test("Le cache de fichiers est retranché de la mémoire, comme le fait docker")
    func subtractsFileCache() {
        let sample = Docker.parseStats(from: line).first
        // Typé à la main : le Swift de la CI compare sinon un `Int64?` à une
        // soustraction de littéraux et déclare 921600 différent de 921600.
        let expected: Int64 = 921_600
        #expect(sample?.memoryBytes == expected)
    }

    @Test("Le trafic additionne toutes les interfaces, dans les deux sens")
    func sumsNetworkInterfaces() {
        let sample = Docker.parseStats(from: line).first
        let traffic: UInt64 = 3_172
        let cpu: UInt64 = 162_844_000
        #expect(sample?.networkBytes == traffic)
        #expect(sample?.cpuNanoseconds == cpu)
    }

    @Test("Un conteneur disparu entre-temps ne fait pas échouer le relevé")
    func skipsErrorAnswers() {
        let output = #"{"message":"No such container: abc"}"# + "\n" + line
        #expect(Docker.parseStats(from: output).map(\.id) == ["cf04789fb22d"])
    }
}

// MARK: - docker inspect

@Suite("Détail d'un conteneur")
struct DetailsParsingTests {

    @Test("L'état, la santé, l'environnement et les labels sont lus")
    func readsInspect() {
        let line = """
            {"Id":"abc","RestartCount":4,"State":{"ExitCode":137,"OOMKilled":true,"Error":"",\
            "Health":{"Status":"unhealthy","Log":[{"Output":"first"},{"Output":"connection refused"}]}},\
            "Config":{"Env":["MYSQL_USER=app","EMPTY=","URL=a=b"],"Labels":{"caddy":"app.localhost"}}}
            """
        let details = Docker.parseDetails(from: line)["abc"]

        #expect(details?.exitCode == 137)
        #expect(details?.oomKilled == true)
        #expect(details?.restartCount == 4)
        #expect(details?.health == "unhealthy")
        #expect(details?.healthOutput == "connection refused")
        // Seul le premier « = » sépare la clé de la valeur.
        #expect(details?.env["URL"] == "a=b")
        #expect(details?.env["EMPTY"] == "")
        #expect(details?.routes.map(\.host) == ["app.localhost"])
    }
}

// MARK: - Routes

@Suite("Noms d'hôte d'un reverse proxy")
struct RouteTests {

    /// Labels réels d'un service derrière Traefik v3.
    let traefik = [
        "traefik.http.routers.app-ssl.entryPoints": "websecure",
        "traefik.http.routers.app-ssl.tls": "true",
        "traefik.http.routers.app-ssl.rule":
            "Host(`app.local`) || HostRegexp(`^[a-z0-9-]+\\.app\\.local$`) || Host(`app.dev`)",
        "traefik.http.routers.app.entryPoints": "web",
        "traefik.http.routers.app.rule":
            "Host(`app.local`) || Host(`app.dev`) || Host(`192.168.2.11`)",
    ]

    @Test("Les hôtes sont lus dans l'ordre de la règle, sans les expressions régulières")
    func readsHosts() {
        #expect(Routes.parse(labels: traefik).map(\.host) == ["app.local", "app.dev"])
    }

    @Test("Déclarée en HTTP et en HTTPS, une adresse s'ouvre en HTTPS")
    func prefersSecure() {
        let route = Routes.parse(labels: traefik).first
        #expect(route?.url?.absoluteString == "https://app.local")
    }

    @Test("Une adresse IP n'est pas un nom")
    func skipsAddresses() {
        #expect(!Routes.parse(labels: traefik).contains { $0.host == "192.168.2.11" })
    }

    @Test("Le préfixe de chemin fait partie de l'adresse")
    func keepsPathPrefix() {
        let labels = [
            "traefik.http.routers.vite.rule": "(Host(`app.local`)) && PathPrefix(`/vite`)"
        ]
        let route = Routes.parse(labels: labels).first
        #expect(route?.display == "app.local/vite")
        #expect(route?.url?.absoluteString == "http://app.local/vite")
    }

    @Test("Plusieurs hôtes dans un seul Host()")
    func readsHostLists() {
        let labels = ["traefik.http.routers.a.rule": "Host(`a.test`, `b.test`)"]
        #expect(Routes.parse(labels: labels).map(\.host) == ["a.test", "b.test"])
    }

    @Test("nginx-proxy déclare ses hôtes dans VIRTUAL_HOST")
    func readsVirtualHost() {
        let routes = Routes.parse(labels: [:], env: ["VIRTUAL_HOST": "a.test,*.b.test"])
        #expect(routes.map(\.host) == ["a.test"])
    }

    @Test("Sans proxy, aucune route")
    func handlesNoLabels() {
        #expect(Routes.parse(labels: ["maintainer": "x"]).isEmpty)
    }
}

// MARK: - Diagnostic

@Suite("Diagnostic d'un conteneur arrêté")
struct DiagnosisTests {

    func container(_ state: Container.State, status: String = "") -> Container {
        Container(
            id: "abc", name: "app-web-1", image: "nginx", state: state, status: status, ports: [],
            project: "app", service: "web")
    }

    func diagnose(
        _ container: Container, _ details: ContainerDetails?, inRunningGroup: Bool = true
    ) -> Diagnosis? {
        Diagnosis.diagnose(
            container, details: details, isInRunningGroup: inRunningGroup, vmMemoryGiB: 12)
    }

    @Test("Tué par manque de mémoire, c'est dit — même si le code est 137")
    func reportsOutOfMemory() {
        let details = ContainerDetails(exitCode: 137, oomKilled: true)
        #expect(diagnose(container(.exited), details)?.summary == "out of memory")
    }

    @Test("137 sans drapeau mémoire n'accuse pas la mémoire")
    func doesNotBlameMemoryWithoutProof() {
        let details = ContainerDetails(exitCode: 137)
        #expect(diagnose(container(.exited), details)?.summary == "killed")
    }

    /// Éteindre la VM laisse des 255 partout : ce n'est pas une panne.
    @Test("Dans un projet entièrement arrêté, un code d'erreur ne dit rien")
    func staysQuietWhenWholeProjectIsStopped() {
        let details = ContainerDetails(exitCode: 255)
        #expect(diagnose(container(.exited), details, inRunningGroup: false) == nil)
    }

    @Test(
        "Une fin normale ou un arrêt demandé n'est pas une panne",
        arguments: [0, 130, 143])
    func ignoresQuietExitCodes(code: Int) {
        #expect(diagnose(container(.exited), ContainerDetails(exitCode: code)) == nil)
    }

    @Test("Un port déjà pris est reconnu dans le message du démon")
    func recognisesPortConflict() {
        let details = ContainerDetails(
            exitCode: 128,
            error:
                "driver failed programming external connectivity: Bind for 0.0.0.0:80 failed: port is already allocated"
        )
        let diagnosis = diagnose(container(.created), details)
        #expect(diagnosis?.summary == "port already in use")
        #expect(diagnosis?.verbatim == details.error)
    }

    @Test("Un conteneur en marche mais en mauvaise santé est signalé")
    func reportsUnhealthy() {
        let details = ContainerDetails(health: "unhealthy", healthOutput: "connection refused\n")
        let diagnosis = diagnose(container(.running, status: "Up 2 minutes (unhealthy)"), details)
        #expect(diagnosis?.summary == "unhealthy")
        #expect(diagnosis?.verbatim == "connection refused")
    }

    @Test("Un conteneur en marche et sain n'a rien à signaler")
    func staysQuietWhenHealthy() {
        #expect(diagnose(container(.running, status: "Up 2 minutes (healthy)"), nil) == nil)
    }
}

// MARK: - Activité

@Suite("Détection des projets inactifs")
struct UsageHistoryTests {

    let start = Date(timeIntervalSince1970: 1_000_000)

    func sample(cpu: UInt64 = 0, network: UInt64 = 0) -> StatsSample {
        StatsSample(id: "c1", cpuNanoseconds: cpu, memoryBytes: 1_000, networkBytes: network)
    }

    @Test("Le processeur est un débit entre deux relevés")
    func computesCPUPercent() {
        var history = UsageHistory()
        let first = history.ingest([sample(cpu: 0)], projects: ["c1": "app"], at: start)
        #expect(first["c1"]?.cpuPercent == nil)

        // Une demi-seconde de processeur en dix secondes : 5 % d'un cœur.
        let second = history.ingest(
            [sample(cpu: 500_000_000)], projects: ["c1": "app"], at: start + 10)
        #expect(second["c1"]?.cpuPercent == 5)
    }

    @Test("Sans trafic, l'inactivité s'accumule")
    func accumulatesIdleTime() {
        var history = UsageHistory()
        _ = history.ingest([sample()], projects: ["c1": "app"], at: start)
        for minute in 1...120 {
            _ = history.ingest(
                [sample(network: UInt64(minute) * 300)], projects: ["c1": "app"],
                at: start + Double(minute) * 60)
        }
        #expect(history.idleDuration(of: "app", at: start + 7_200) == 7_200)
    }

    @Test("Du trafic remet le compteur à zéro")
    func trafficResetsIdleTime() {
        var history = UsageHistory()
        _ = history.ingest([sample()], projects: ["c1": "app"], at: start)
        _ = history.ingest([sample()], projects: ["c1": "app"], at: start + 60)
        _ = history.ingest([sample(network: 500_000)], projects: ["c1": "app"], at: start + 120)
        #expect(history.idleDuration(of: "app", at: start + 120) == 0)
    }

    /// Un serveur Vite au repos tourne à 2–5 % : ce n'est pas de l'usage.
    @Test("Un fond de processeur ne compte pas comme de l'activité")
    func idleCPUIsNotActivity() {
        var history = UsageHistory()
        _ = history.ingest([sample()], projects: ["c1": "app"], at: start)
        // 3 % d'un cœur pendant une minute.
        _ = history.ingest(
            [sample(cpu: 1_800_000_000)], projects: ["c1": "app"], at: start + 60)
        #expect(history.idleDuration(of: "app", at: start + 60) == 60)
    }

    @Test("La veille du Mac ne compte pas comme de l'inactivité")
    func sleepDoesNotCount() {
        var history = UsageHistory()
        _ = history.ingest([sample()], projects: ["c1": "app"], at: start)
        _ = history.ingest([sample()], projects: ["c1": "app"], at: start + 60)
        // Huit heures capot fermé.
        _ = history.ingest([sample()], projects: ["c1": "app"], at: start + 60 + 28_800)
        #expect(history.idleDuration(of: "app", at: start + 60 + 28_800) == 60)
    }

    @Test("Un conteneur redémarré vaut une activité")
    func restartCountsAsActivity() {
        var history = UsageHistory()
        _ = history.ingest([sample(cpu: 9_000)], projects: ["c1": "app"], at: start)
        _ = history.ingest([sample(cpu: 9_500)], projects: ["c1": "app"], at: start + 600)
        // Les compteurs repartent de zéro après un redémarrage.
        _ = history.ingest([sample(cpu: 10)], projects: ["c1": "app"], at: start + 660)
        #expect(history.idleDuration(of: "app", at: start + 660) == 0)
    }
}

// MARK: - Bases de données

@Suite("Chaîne de connexion")
struct DatabaseLinkTests {

    func container(image: String, port: Int, containerPort: Int) -> Container {
        Container(
            id: "abc", name: "db", image: image, state: .running, status: "",
            ports: [PortMapping(hostPort: port, containerPort: containerPort, protocolName: "tcp")])
    }

    @Test("MariaDB : utilisateur, mot de passe échappé, port publié et base")
    func buildsMySQLLink() {
        let link = DatabaseLink.url(
            for: container(image: "mariadb:11", port: 3309, containerPort: 3306),
            env: [
                "MARIADB_USER": "app", "MARIADB_PASSWORD": "p@ss:word", "MARIADB_DATABASE": "shop",
            ])
        #expect(link == "mysql://app:p%40ss%3Aword@127.0.0.1:3309/shop")
    }

    @Test("Sans utilisateur déclaré, MySQL se connecte en root")
    func fallsBackToRoot() {
        let link = DatabaseLink.url(
            for: container(image: "mysql:8", port: 3306, containerPort: 3306),
            env: ["MYSQL_ROOT_PASSWORD": "secret"])
        #expect(link == "mysql://root:secret@127.0.0.1:3306/")
    }

    @Test("Postgres : la base par défaut porte le nom de l'utilisateur")
    func buildsPostgresLink() {
        let link = DatabaseLink.url(
            for: container(image: "postgres:16", port: 5433, containerPort: 5432),
            env: ["POSTGRES_USER": "app", "POSTGRES_PASSWORD": "pw"])
        #expect(link == "postgresql://app:pw@127.0.0.1:5433/app")
    }

    @Test("Une base non publiée sur l'hôte n'a pas d'adresse à donner")
    func needsPublishedPort() {
        let unpublished = Container(
            id: "abc", name: "db", image: "redis:alpine", state: .running, status: "", ports: [])
        #expect(DatabaseLink.url(for: unpublished, env: [:]) == nil)
    }

    @Test("Une image quelconque n'est pas une base")
    func ignoresOtherImages() {
        #expect(
            DatabaseLink.url(for: container(image: "nginx", port: 80, containerPort: 80), env: [:])
                == nil)
    }
}
