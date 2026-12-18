import Foundation

// Ce que Cocker sait d'un conteneur au-delà de `docker ps` : ce qu'il
// consomme, par où on y accède, et pourquoi il s'est arrêté.

// MARK: - Consommation

/// Compteurs bruts d'un conteneur à un instant donné.
///
/// Ce sont des cumuls depuis son démarrage : c'est l'écart entre deux relevés
/// qui renseigne, jamais la valeur seule.
struct StatsSample: Equatable, Sendable {
    var id: String
    var cpuNanoseconds: UInt64
    var memoryBytes: Int64
    var networkBytes: UInt64
}

/// Ce qu'un conteneur consomme, tel qu'on l'affiche.
struct ContainerStats: Equatable, Sendable {
    var memoryBytes: Int64
    /// Part d'un cœur, comme `docker stats` : 100 = un cœur plein. `nil` au
    /// premier relevé, faute de point de comparaison.
    var cpuPercent: Double?
}

// MARK: - Accès

/// Une adresse lisible sous laquelle un conteneur répond, déclarée par un
/// reverse proxy (Traefik, Caddy, nginx-proxy).
struct Route: Hashable, Sendable, Identifiable {
    var host: String
    var path: String = ""
    var isSecure: Bool

    var id: String { display }
    var display: String { host + path }
    var url: URL? { URL(string: (isSecure ? "https://" : "http://") + host + path) }
}

// MARK: - Détail

/// Ce que `docker inspect` dit d'un conteneur et que `docker ps` tait.
struct ContainerDetails: Equatable, Sendable {
    var exitCode: Int = 0
    var oomKilled = false
    /// Message du démon quand le conteneur n'a même pas pu démarrer.
    var error = ""
    var restartCount = 0
    /// `healthy`, `unhealthy`, `starting` — `nil` sans healthcheck.
    var health: String?
    /// Sortie du dernier healthcheck.
    var healthOutput: String?
    var env: [String: String] = [:]
    var labels: [String: String] = [:]

    /// Dossier du `compose.yaml`, que Compose note sur chaque conteneur.
    var workingDirectory: String? {
        labels["com.docker.compose.project.working_dir"].flatMap { $0.isEmpty ? nil : $0 }
    }

    var routes: [Route] { Routes.parse(labels: labels, env: env) }
}

// MARK: - Routes

/// Lecture des noms d'hôte déclarés pour un reverse proxy.
///
/// Cocker ne route rien lui-même : il montre les noms que le proxy de
/// l'utilisateur sert déjà, là où il n'affichait qu'un numéro de port.
enum Routes {

    static func parse(labels: [String: String], env: [String: String] = [:]) -> [Route] {
        var routes: [Route] = []

        // Traefik v2/v3 : `traefik.http.routers.<nom>.rule`.
        let prefix = "traefik.http.routers."
        let routers = Set(
            labels.keys
                .filter { $0.hasPrefix(prefix) }
                .compactMap {
                    $0.dropFirst(prefix.count).split(separator: ".").first.map(String.init)
                }
        )
        for router in routers.sorted() {
            let base = prefix + router + "."
            var rule: String?
            var isSecure = false
            for (key, value) in labels where key.hasPrefix(base) {
                let field = key.dropFirst(base.count).lowercased()
                if field == "rule" {
                    rule = value
                } else if field.hasPrefix("tls") {
                    isSecure = isSecure || value.lowercased() != "false"
                } else if field == "entrypoints" {
                    let entry = value.lowercased()
                    isSecure =
                        isSecure || entry.contains("secure") || entry.contains("https")
                        || entry.contains("443")
                }
            }
            guard let rule else { continue }
            let path = arguments(of: "PathPrefix", in: rule).first ?? ""
            for host in arguments(of: "Host", in: rule) {
                routes.append(Route(host: host, path: path, isSecure: isSecure))
            }
        }

        // caddy-docker-proxy : `caddy=app.localhost`. Caddy sert en HTTPS.
        if let caddy = labels["caddy"] {
            for host in hosts(in: caddy) {
                routes.append(Route(host: host, isSecure: true))
            }
        }

        // nginx-proxy : variable `VIRTUAL_HOST`.
        if let virtualHost = env["VIRTUAL_HOST"] {
            for host in hosts(in: virtualHost) {
                routes.append(Route(host: host, isSecure: false))
            }
        }

        return deduplicated(routes)
    }

    /// Les arguments entre accents graves d'un appel `Nom(`a`, `b`)`.
    ///
    /// `HostRegexp(` ne correspond pas à `Host(` : la parenthèse suit
    /// directement le nom, donc les expressions régulières sont ignorées
    /// d'office — on ne saurait pas quoi ouvrir.
    private static func arguments(of matcher: String, in rule: String) -> [String] {
        var found: [String] = []
        var remainder = Substring(rule)
        let needle = matcher + "("

        while let range = remainder.range(of: needle) {
            // « Host( » ne doit pas être la fin d'un autre nom (`XHost(`).
            let isWordStart =
                range.lowerBound == remainder.startIndex
                || !remainder[remainder.index(before: range.lowerBound)].isLetter
            let afterOpen = remainder[range.upperBound...]
            guard let close = afterOpen.firstIndex(of: ")") else { break }

            if isWordStart {
                let inside = afterOpen[..<close].split(
                    separator: "`", omittingEmptySubsequences: false)
                // Un morceau sur deux est entre accents graves.
                for (index, piece) in inside.enumerated() where index % 2 == 1 {
                    found.append(String(piece))
                }
            }
            remainder = afterOpen[afterOpen.index(after: close)...]
        }
        return found
    }

    private static func hosts(in list: String) -> [String] {
        list
            .split(whereSeparator: { $0 == "," || $0 == " " })
            .map {
                $0.replacingOccurrences(of: "https://", with: "").replacingOccurrences(
                    of: "http://", with: "")
            }
            .filter { !$0.isEmpty && !$0.contains("*") }
    }

    /// Une même adresse est souvent déclarée deux fois, en HTTP et en HTTPS :
    /// on garde la version sûre. Les adresses IP ne sont pas des noms.
    private static func deduplicated(_ routes: [Route]) -> [Route] {
        var order: [String] = []
        var best: [String: Route] = [:]
        for route in routes where !isAddress(route.host) {
            if let known = best[route.display] {
                if route.isSecure && !known.isSecure { best[route.display] = route }
            } else {
                best[route.display] = route
                order.append(route.display)
            }
        }
        return order.compactMap { best[$0] }
    }

    private static func isAddress(_ host: String) -> Bool {
        host.contains(":") || host.allSatisfy { $0.isNumber || $0 == "." }
    }
}

// MARK: - Diagnostic

/// Pourquoi un conteneur ne tourne pas comme il devrait, en clair.
///
/// Tout est clé de traduction : `summary` tient à côté du nom, `explanation`
/// se déplie dessous. Les arguments sont injectés à l'affichage.
struct Diagnosis: Equatable, Sendable {
    var summary: String
    var explanation: String
    var arguments: [String] = []
    /// Texte brut de docker à montrer tel quel, quand il y en a un.
    var verbatim: String?
    /// Faux quand la cause la plus probable n'est pas une panne du conteneur.
    var isSevere = true

    /// Codes de sortie qui ne signalent pas une panne : fin normale, Ctrl-C,
    /// et l'arrêt demandé poliment par `docker stop`.
    static let quietExitCodes: Set<Int> = [0, 130, 143]

    /// Un conteneur arrêté n'est suspect que si le reste de son projet tourne
    /// (`isInRunningGroup`) : éteindre la VM laisse des 255 partout, et ce
    /// n'est pas une panne.
    static func diagnose(
        _ container: Container,
        details: ContainerDetails?,
        isInRunningGroup: Bool,
        vmMemoryGiB: Double
    ) -> Diagnosis? {
        switch container.state {
        case .restarting:
            return Diagnosis(
                summary: "restart loop",
                explanation:
                    "It crashes right after starting and Docker keeps restarting it (%@ times so far). Its last lines usually say why.",
                arguments: [String(details?.restartCount ?? 0)]
            )

        case .running:
            guard container.isUnhealthy else { return nil }
            return Diagnosis(
                summary: "unhealthy",
                explanation: "It runs, but its health check keeps failing. The last check said:",
                verbatim: details?.healthOutput?.trimmingCharacters(in: .whitespacesAndNewlines)
            )

        case .exited, .dead, .created:
            guard isInRunningGroup, let details else { return nil }

            if !details.error.isEmpty {
                let isPortTaken =
                    details.error.contains("port is already allocated")
                    || details.error.contains("address already in use")
                return Diagnosis(
                    summary: isPortTaken ? "port already in use" : "could not start",
                    explanation: isPortTaken
                        ? "Another program already listens on a port this container publishes. Docker said:"
                        : "Docker could not start it. It said:",
                    verbatim: details.error
                )
            }

            guard container.state != .created else { return nil }

            if details.oomKilled {
                return Diagnosis(
                    summary: "out of memory",
                    explanation:
                        "It was killed for using too much memory: either it hit its own limit, or the VM (%@ GiB) ran out. Give the VM more memory in Settings, or stop a project you are not using.",
                    arguments: [vmMemoryGiB.formatted(.number.precision(.fractionLength(0...1)))]
                )
            }

            guard !quietExitCodes.contains(details.exitCode) else { return nil }
            let code = String(details.exitCode)

            switch details.exitCode {
            case 137:
                return Diagnosis(
                    summary: "killed",
                    explanation:
                        "Something killed it outright (code 137). Docker did not flag a memory problem, so it was most likely a `docker kill`, or a stop it did not answer in time."
                )
            case 139:
                return Diagnosis(
                    summary: "crashed",
                    explanation:
                        "The program inside crashed (segmentation fault, code 139). With an x86 image on Apple silicon, enabling Rosetta in Settings often fixes it."
                )
            case 126, 127:
                return Diagnosis(
                    summary: "command not found",
                    explanation:
                        "The command it is supposed to run does not exist or cannot be executed (code %@). Check `command` and `entrypoint` in the Compose file.",
                    arguments: [code]
                )
            case 255:
                // Ambigu : c'est le code que docker laisse à tout ce qui
                // tournait quand le démon s'est arrêté, mais aussi celui d'une
                // erreur fatale PHP. Mesuré ici : un MariaDB « ready for
                // connections » jusqu'à sa dernière ligne finit en 255 quand
                // la VM s'éteint.
                return Diagnosis(
                    summary: "interrupted",
                    explanation:
                        "It ended with code 255 and was not started again with the rest of the project. That is usually Docker itself stopping under it (VM shut down, Mac asleep) rather than a crash. Its last lines:",
                    isSevere: false
                )
            default:
                return Diagnosis(
                    summary: "stopped on an error",
                    explanation:
                        "It stopped by itself with an error (code %@) while the rest of the project runs. Its last lines:",
                    arguments: [code]
                )
            }

        case .paused, .removing, .unknown:
            return nil
        }
    }
}

// MARK: - Activité

/// Mémoire des relevés : transforme des cumuls en débits, et retient depuis
/// quand chaque projet ne fait plus rien.
///
/// Le signal d'activité est le réseau, pas le processeur. Mesuré sur une
/// machine réelle : un serveur Vite au repos brûle 2 à 5 % d'un cœur à
/// surveiller ses fichiers, alors qu'un projet que personne ne consulte
/// échange quelques centaines d'octets par minute.
struct UsageHistory: Sendable {
    /// En dessous, c'est le bruit de fond d'un projet que personne n'utilise.
    static let activeBytesPerMinute: Double = 16 * 1_024
    /// Au-dessus, quelque chose travaille pour de bon (build, tests, import).
    static let activeCPUPercent: Double = 50
    /// Un trou plus long que ça entre deux relevés, c'est le Mac qui dormait.
    static let sleepGap: TimeInterval = 300

    private var previous: [String: StatsSample] = [:]
    private var previousDate: Date?
    private(set) var lastActive: [String: Date] = [:]

    /// Intègre un relevé. `projects` associe chaque conteneur à son projet.
    mutating func ingest(
        _ samples: [StatsSample], projects: [String: String], at now: Date
    ) -> [String: ContainerStats] {
        let elapsed = previousDate.map { now.timeIntervalSince($0) } ?? 0

        // Le temps passé capot fermé ne compte pas comme de l'inactivité :
        // sinon on éteindrait tout au premier réveil du matin.
        if elapsed > Self.sleepGap {
            lastActive = lastActive.mapValues { $0.addingTimeInterval(elapsed) }
        }

        var stats: [String: ContainerStats] = [:]
        var bytes: [String: Double] = [:]
        var cpu: [String: Double] = [:]
        var fresh = Set<String>()

        for sample in samples {
            var percent: Double?
            let project = projects[sample.id]

            if let before = previous[sample.id], elapsed > 0,
                sample.cpuNanoseconds >= before.cpuNanoseconds
            {
                let seconds = Double(sample.cpuNanoseconds - before.cpuNanoseconds) / 1_000_000_000
                percent = seconds / elapsed * 100
                if let project {
                    cpu[project, default: 0] += seconds / elapsed * 100
                    if sample.networkBytes >= before.networkBytes {
                        bytes[project, default: 0] += Double(
                            sample.networkBytes - before.networkBytes)
                    }
                }
            } else if let project {
                // Jamais vu, ou redémarré depuis : quelqu'un vient d'y toucher.
                fresh.insert(project)
            }
            stats[sample.id] = ContainerStats(memoryBytes: sample.memoryBytes, cpuPercent: percent)
        }

        let running = Set(samples.compactMap { projects[$0.id] })
        for project in running {
            let perMinute = elapsed > 0 ? (bytes[project] ?? 0) / elapsed * 60 : 0
            let isActive =
                fresh.contains(project)
                || lastActive[project] == nil
                || perMinute >= Self.activeBytesPerMinute
                || (cpu[project] ?? 0) >= Self.activeCPUPercent
            if isActive { lastActive[project] = now }
        }
        lastActive = lastActive.filter { running.contains($0.key) }

        previous = Dictionary(samples.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        previousDate = now
        return stats
    }

    func idleDuration(of project: String, at now: Date) -> TimeInterval? {
        lastActive[project].map { now.timeIntervalSince($0) }
    }

    /// Remet le compteur d'inactivité d'un projet à zéro.
    mutating func touch(_ project: String, at now: Date) { lastActive[project] = now }

    mutating func reset() { self = UsageHistory() }
}

// MARK: - Bases de données

/// Chaîne de connexion d'une base publiée sur l'hôte, prête à coller dans un
/// client ou un `.env`.
enum DatabaseLink {

    static func url(for container: Container, env: [String: String]) -> String? {
        let image = container.image.lowercased()

        func hostPort(_ containerPort: Int) -> Int? {
            container.ports.first { $0.containerPort == containerPort && $0.isWebLikely }?.hostPort
        }
        func escaped(_ text: String) -> String {
            var allowed = CharacterSet.urlUserAllowed
            allowed.remove(charactersIn: ":@/")
            return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
        }
        func credentials(_ user: String?, _ password: String?) -> String {
            guard let user, !user.isEmpty else { return "" }
            guard let password, !password.isEmpty else { return escaped(user) + "@" }
            return escaped(user) + ":" + escaped(password) + "@"
        }

        if image.contains("mysql") || image.contains("mariadb") || image.contains("percona") {
            guard let port = hostPort(3306) else { return nil }
            let user = env["MYSQL_USER"] ?? env["MARIADB_USER"] ?? "root"
            let password =
                user == "root"
                ? env["MYSQL_ROOT_PASSWORD"] ?? env["MARIADB_ROOT_PASSWORD"]
                : env["MYSQL_PASSWORD"] ?? env["MARIADB_PASSWORD"]
            let database = env["MYSQL_DATABASE"] ?? env["MARIADB_DATABASE"] ?? ""
            return "mysql://\(credentials(user, password))127.0.0.1:\(port)/\(database)"
        }

        if image.contains("postgres") || image.contains("postgis") || image.contains("timescale") {
            guard let port = hostPort(5432) else { return nil }
            let user = env["POSTGRES_USER"] ?? "postgres"
            let database = env["POSTGRES_DB"] ?? user
            return
                "postgresql://\(credentials(user, env["POSTGRES_PASSWORD"]))127.0.0.1:\(port)/\(database)"
        }

        if image.contains("mongo") {
            guard let port = hostPort(27017) else { return nil }
            let login = credentials(
                env["MONGO_INITDB_ROOT_USERNAME"], env["MONGO_INITDB_ROOT_PASSWORD"])
            return "mongodb://\(login)127.0.0.1:\(port)"
        }

        if image.contains("redis") || image.contains("valkey") {
            guard let port = hostPort(6379) else { return nil }
            return "redis://127.0.0.1:\(port)"
        }

        return nil
    }
}
