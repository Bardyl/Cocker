import Foundation

/// Dialogue avec le démon Docker via le CLI.
enum Docker {

    private static func binary() throws -> String {
        guard let path = Shell.which("docker") else {
            throw Shell.Failure(command: "docker", message: "The docker CLI is not installed.")
        }
        return path
    }

    /// Une app GUI ne lit pas forcément le contexte docker actif : on pointe
    /// explicitement la socket de colima quand elle existe.
    private static func environment() -> [String: String] {
        let socket = Colima.dockerSocketPath()
        guard FileManager.default.fileExists(atPath: socket) else { return [:] }
        return ["DOCKER_HOST": "unix://" + socket]
    }

    /// La socket de la VM est-elle en place ?
    ///
    /// Tant qu'elle manque, `DOCKER_HOST` n'est pas posé et le CLI retombe sur
    /// `/var/run/docker.sock` — un chemin que Cocker n'utilise jamais, et qui
    /// donne un message d'erreur incompréhensible pour l'utilisateur.
    static var isSocketAvailable: Bool {
        FileManager.default.fileExists(atPath: Colima.dockerSocketPath())
    }

    /// docker ne distingue pas « démon injoignable » par son code de retour :
    /// il faut lire le message. Pendant qu'une VM se réveille, c'est un état
    /// d'attente, pas une panne.
    static func isDaemonUnreachable(_ message: String) -> Bool {
        let lowered = message.lowercased()
        return lowered.contains("cannot connect to the docker daemon")
            || lowered.contains("failed to connect to the docker api")
            || lowered.contains("is the docker daemon running")
            || lowered.contains("no such file or directory")
    }

    // MARK: - Conteneurs

    /// Tous les conteneurs, en marche ou non.
    static func containers() async throws -> [Container] {
        let docker = try binary()
        let result = try await Shell.run(
            docker,
            ["ps", "--all", "--no-trunc", "--format", "{{json .}}"],
            environment: environment()
        )
        guard result.isSuccess else {
            throw Shell.Failure(command: "docker ps", message: result.failureMessage)
        }
        return parseContainers(from: result.stdout)
    }

    /// Séparé de l'appel au CLI pour être testable sans démon Docker.
    /// C'est le morceau qui casse quand docker change le format de sa sortie.
    static func parseContainers(from output: String) -> [Container] {
        output
            .split(separator: "\n")
            .compactMap { RawContainer.decode(String($0))?.asContainer() }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    /// Regroupe par projet Compose. Les conteneurs isolés finissent ensemble
    /// dans un groupe fourre-tout, placé en dernier.
    static func group(_ containers: [Container]) -> [ContainerGroup] {
        var byProject: [String: [Container]] = [:]
        for container in containers {
            let key =
                container.project?.isEmpty == false
                ? container.project!
                : ContainerGroup.looseName
            byProject[key, default: []].append(container)
        }

        return
            byProject
            .map { ContainerGroup(name: $0.key, containers: $0.value) }
            .sorted { left, right in
                // Le fourre-tout passe toujours en dernier.
                if left.isLoose != right.isLoose { return right.isLoose }
                return left.name.localizedStandardCompare(right.name) == .orderedAscending
            }
    }

    // MARK: - Actions

    enum Action: String {
        case start, stop, restart

        var label: String {
            switch self {
            case .start: "Start"
            case .stop: "Stop"
            case .restart: "Restart"
            }
        }
    }

    static func perform(_ action: Action, on containerID: String) async throws {
        let docker = try binary()
        try await Shell.runOrThrow(
            docker, [action.rawValue, containerID], environment: environment())
    }

    /// Applique une action à tout un projet Compose, en parallèle.
    static func perform(_ action: Action, on group: ContainerGroup) async throws {
        try await withThrowingTaskGroup(of: Void.self) { tasks in
            for container in group.containers {
                tasks.addTask { try await perform(action, on: container.id) }
            }
            try await tasks.waitForAll()
        }
    }

    static func logs(for containerID: String, lines: Int = 300) async throws -> String {
        let docker = try binary()
        let result = try await Shell.run(
            docker,
            ["logs", "--tail", String(lines), containerID],
            environment: environment()
        )
        // Beaucoup d'images écrivent leurs logs sur stderr : les deux comptent.
        let combined = result.stdout + result.stderr
        guard result.isSuccess || !combined.isEmpty else {
            throw Shell.Failure(command: "docker logs", message: result.failureMessage)
        }
        return combined
    }

    // MARK: - Consommation

    /// Relevé des compteurs de chaque conteneur, par l'API du démon.
    ///
    /// `docker stats` aurait suffi pour l'affichage, mais il arrondit à trois
    /// chiffres (« 1.23GB ») : impossible d'y lire quelques kilo-octets de
    /// trafic, et c'est justement ce qui distingue un projet utilisé d'un
    /// projet oublié. L'API donne les cumuls exacts, et répond en 0,04 s là où
    /// `docker stats` en met 1,6 à échantillonner.
    static func stats(for ids: [String]) async throws -> [StatsSample] {
        guard !ids.isEmpty else { return [] }
        let socket = Colima.dockerSocketPath()
        let urls = ids.map { "http://docker/containers/\($0)/stats?stream=false&one-shot=true" }
        let result = try await Shell.run(
            "/usr/bin/curl",
            ["--silent", "--max-time", "10", "--unix-socket", socket, "--write-out", "\n"] + urls
        )
        guard result.isSuccess else {
            throw Shell.Failure(command: "docker stats", message: result.failureMessage)
        }
        return parseStats(from: result.stdout)
    }

    /// Séparé de l'appel pour être testable. Une réponse d'erreur (conteneur
    /// disparu entre-temps) n'a pas d'`id` : elle est ignorée.
    static func parseStats(from output: String) -> [StatsSample] {
        output
            .split(separator: "\n")
            .compactMap { RawStats.decode(String($0))?.asSample() }
    }

    // MARK: - Détail

    /// `docker inspect` de plusieurs conteneurs d'un coup, indexé par id.
    static func details(for ids: [String]) async throws -> [String: ContainerDetails] {
        guard !ids.isEmpty else { return [:] }
        let docker = try binary()
        let result = try await Shell.run(
            docker,
            ["inspect", "--format", "{{json .}}"] + ids,
            environment: environment()
        )
        // Un id disparu entre-temps fait échouer la commande sans empêcher
        // les autres de sortir : on prend ce qui est lisible.
        guard result.isSuccess || !result.stdout.isEmpty else {
            throw Shell.Failure(command: "docker inspect", message: result.failureMessage)
        }
        return parseDetails(from: result.stdout)
    }

    /// Séparé de l'appel au CLI pour être testable.
    static func parseDetails(from output: String) -> [String: ContainerDetails] {
        var details: [String: ContainerDetails] = [:]
        for line in output.split(separator: "\n") {
            guard let raw = RawInspect.decode(String(line)), let id = raw.id else { continue }
            details[id] = raw.asDetails()
        }
        return details
    }

    // MARK: - Disque

    static func diskUsage() async throws -> DiskUsage {
        let docker = try binary()
        let result = try await Shell.run(
            docker,
            ["system", "df", "--format", "{{json .}}"],
            environment: environment()
        )
        guard result.isSuccess else {
            throw Shell.Failure(command: "docker system df", message: result.failureMessage)
        }
        return parseDiskUsage(from: result.stdout)
    }

    /// Séparé de l'appel au CLI pour être testable.
    static func parseDiskUsage(from output: String) -> DiskUsage {
        var usage = DiskUsage()
        for line in output.split(separator: "\n") {
            guard let row = RawDiskRow.decode(String(line)) else { continue }
            let size = ByteSize.parse(row.size)
            switch row.kind.lowercased() {
            case "images": usage.imagesBytes = size
            case "containers": usage.containersBytes = size
            case "local volumes": usage.volumesBytes = size
            default: break
            }
            usage.reclaimableBytes += ByteSize.parse(row.reclaimable)
        }
        return usage
    }

    /// Supprime les objets inutilisés. Destructif : l'appelant confirme.
    static func prune(
        includeVolumes: Bool, onOutput: @escaping @Sendable (String) -> Void
    ) async throws {
        let docker = try binary()
        var arguments = ["system", "prune", "--force"]
        if includeVolumes { arguments.append("--volumes") }
        onOutput("$ docker " + arguments.joined(separator: " "))
        try await Shell.runOrThrow(
            docker, arguments, environment: environment(), onOutput: onOutput)
    }
}

// MARK: - Décodage

/// La ligne JSON produite par `docker ps --format '{{json .}}'`.
private struct RawContainer: Decodable {
    var id: String?
    var names: String?
    var image: String?
    var state: String?
    var status: String?
    var ports: String?
    var labels: String?

    enum CodingKeys: String, CodingKey {
        case id = "ID"
        case names = "Names"
        case image = "Image"
        case state = "State"
        case status = "Status"
        case ports = "Ports"
        case labels = "Labels"
    }

    static func decode(_ line: String) -> RawContainer? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(RawContainer.self, from: data)
    }

    func asContainer() -> Container? {
        guard let id, !id.isEmpty else { return nil }
        let parsedLabels = Self.parseLabels(labels)
        // `docker ps` sépare les noms par une virgule quand un conteneur en a
        // plusieurs ; le premier suffit.
        let name = names?.split(separator: ",").first.map(String.init) ?? String(id.prefix(12))

        return Container(
            id: id,
            name: name,
            image: image ?? "—",
            state: Container.State(rawValue: state?.lowercased() ?? "") ?? .unknown,
            status: status ?? "",
            ports: Self.parsePorts(ports),
            project: parsedLabels["com.docker.compose.project"],
            service: parsedLabels["com.docker.compose.service"]
        )
    }

    /// `Labels` est une liste `clé=valeur` séparée par des virgules.
    private static func parseLabels(_ raw: String?) -> [String: String] {
        guard let raw, !raw.isEmpty else { return [:] }
        var labels: [String: String] = [:]
        for pair in raw.split(separator: ",") {
            guard let separator = pair.firstIndex(of: "=") else { continue }
            let key = String(pair[pair.startIndex..<separator])
            let value = String(pair[pair.index(after: separator)...])
            labels[key] = value
        }
        return labels
    }

    /// `Ports` ressemble à « 0.0.0.0:8080->80/tcp, :::8080->80/tcp ».
    /// Les deux entrées décrivent la même publication : on déduplique.
    private static func parsePorts(_ raw: String?) -> [PortMapping] {
        guard let raw, !raw.isEmpty else { return [] }
        var found: [PortMapping] = []
        var seen = Set<String>()

        for entry in raw.split(separator: ",") {
            let text = entry.trimmingCharacters(in: .whitespaces)
            guard let arrow = text.range(of: "->") else { continue }

            let hostSide = String(text[text.startIndex..<arrow.lowerBound])
            let containerSide = String(text[arrow.upperBound...])

            // Côté hôte : « ip:port », l'IPv6 contient elle-même des « : ».
            guard let hostPort = Int(hostSide.split(separator: ":").last ?? "") else { continue }

            let parts = containerSide.split(separator: "/")
            guard let containerPort = Int(parts.first ?? "") else { continue }
            let protocolName = parts.count > 1 ? String(parts[1]) : "tcp"

            let mapping = PortMapping(
                hostPort: hostPort,
                containerPort: containerPort,
                protocolName: protocolName
            )
            if seen.insert(mapping.id).inserted { found.append(mapping) }
        }
        return found.sorted { $0.hostPort < $1.hostPort }
    }
}

/// La réponse de `GET /containers/<id>/stats?one-shot=true`.
private struct RawStats: Decodable {
    struct CPU: Decodable {
        struct Usage: Decodable {
            var total: UInt64?
            enum CodingKeys: String, CodingKey { case total = "total_usage" }
        }
        var usage: Usage?
        enum CodingKeys: String, CodingKey { case usage = "cpu_usage" }
    }

    struct Memory: Decodable {
        var usage: Int64?
        var stats: [String: Int64]?
    }

    struct Network: Decodable {
        var received: UInt64?
        var sent: UInt64?
        enum CodingKeys: String, CodingKey {
            case received = "rx_bytes"
            case sent = "tx_bytes"
        }
    }

    var id: String?
    var cpu: CPU?
    var memory: Memory?
    var networks: [String: Network]?

    enum CodingKeys: String, CodingKey {
        case id
        case cpu = "cpu_stats"
        case memory = "memory_stats"
        case networks
    }

    static func decode(_ line: String) -> RawStats? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(RawStats.self, from: data)
    }

    func asSample() -> StatsSample? {
        guard let id, !id.isEmpty else { return nil }

        // Le cache de fichiers compte dans `usage` mais se libère à la
        // demande : le CLI docker le retranche, on fait pareil. La clé change
        // de nom entre cgroup v2 et v1.
        let cache = memory?.stats?["inactive_file"] ?? memory?.stats?["total_inactive_file"] ?? 0
        let used = max(0, (memory?.usage ?? 0) - cache)

        let traffic = (networks ?? [:]).values.reduce(UInt64(0)) {
            $0 + ($1.received ?? 0) + ($1.sent ?? 0)
        }

        return StatsSample(
            id: id,
            cpuNanoseconds: cpu?.usage?.total ?? 0,
            memoryBytes: used,
            networkBytes: traffic
        )
    }
}

/// Un objet de `docker inspect --format '{{json .}}'`.
private struct RawInspect: Decodable {
    struct State: Decodable {
        struct Health: Decodable {
            struct Entry: Decodable {
                var output: String?
                enum CodingKeys: String, CodingKey { case output = "Output" }
            }
            var status: String?
            var log: [Entry]?
            enum CodingKeys: String, CodingKey {
                case status = "Status"
                case log = "Log"
            }
        }

        var exitCode: Int?
        var oomKilled: Bool?
        var error: String?
        var health: Health?

        enum CodingKeys: String, CodingKey {
            case exitCode = "ExitCode"
            case oomKilled = "OOMKilled"
            case error = "Error"
            case health = "Health"
        }
    }

    struct Config: Decodable {
        var env: [String]?
        var labels: [String: String]?
        enum CodingKeys: String, CodingKey {
            case env = "Env"
            case labels = "Labels"
        }
    }

    var id: String?
    var restartCount: Int?
    var state: State?
    var config: Config?

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case restartCount = "RestartCount"
        case state = "State"
        case config = "Config"
    }

    static func decode(_ line: String) -> RawInspect? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(RawInspect.self, from: data)
    }

    func asDetails() -> ContainerDetails {
        var env: [String: String] = [:]
        for pair in config?.env ?? [] {
            guard let separator = pair.firstIndex(of: "=") else { continue }
            env[String(pair[..<separator])] = String(pair[pair.index(after: separator)...])
        }

        return ContainerDetails(
            exitCode: state?.exitCode ?? 0,
            oomKilled: state?.oomKilled ?? false,
            error: state?.error ?? "",
            restartCount: restartCount ?? 0,
            health: state?.health?.status,
            healthOutput: state?.health?.log?.last?.output,
            env: env,
            labels: config?.labels ?? [:]
        )
    }
}

private struct RawDiskRow: Decodable {
    var kind: String
    var size: String
    var reclaimable: String

    enum CodingKeys: String, CodingKey {
        case kind = "Type"
        case size = "Size"
        case reclaimable = "Reclaimable"
    }

    static func decode(_ line: String) -> RawDiskRow? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(RawDiskRow.self, from: data)
    }
}

/// Docker rend ses tailles en texte (« 1.23GB », « 890MB (45%) »).
enum ByteSize {
    static func parse(_ text: String) -> Int64 {
        // On coupe avant l'éventuel pourcentage entre parenthèses.
        let head = text.split(separator: "(").first.map(String.init) ?? text
        let trimmed = head.trimmingCharacters(in: .whitespaces)

        let digits = trimmed.prefix { $0.isNumber || $0 == "." }
        guard let value = Double(digits) else { return 0 }

        let unit = trimmed.dropFirst(digits.count).trimmingCharacters(in: .whitespaces).uppercased()
        let multiplier: Double =
            switch unit {
            case "B", "": 1
            case "KB", "KIB": 1_024
            case "MB", "MIB": 1_048_576
            case "GB", "GIB": 1_073_741_824
            case "TB", "TIB": 1_099_511_627_776
            default: 1
            }
        return Int64(value * multiplier)
    }

    /// « 412 Mio », « 1,6 Gio » : assez court pour une colonne, et dans les
    /// mêmes unités binaires que les jauges du panneau.
    static func compact(_ bytes: Int64, locale: Locale) -> String {
        let mebibytes = Double(bytes) / 1_048_576
        if mebibytes < 1_000 {
            let value = max(1, mebibytes.rounded())
            return
                "\(value.formatted(.number.precision(.fractionLength(0)).locale(locale))) \(localized("MiB", locale))"
        }
        let value = mebibytes / 1_024
        return
            "\(value.formatted(.number.precision(.fractionLength(1)).locale(locale))) \(localized("GiB", locale))"
    }

    static func format(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useGB, .useMB, .useKB]
        formatter.countStyle = .binary
        return formatter.string(fromByteCount: bytes)
    }
}
