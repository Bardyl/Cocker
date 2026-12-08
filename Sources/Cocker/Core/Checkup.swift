import Foundation

/// Ce que Docker Desktop laisse derrière lui et qui casse le `docker` du
/// terminal une fois qu'on passe à colima.
///
/// Rien de tout ça ne gêne Cocker lui-même — il force `DOCKER_HOST` et trouve
/// ses outils seul. C'est le terminal de l'utilisateur qui en souffre, et en
/// silence : `docker login` qui échoue sur un assistant disparu, une commande
/// introuvable alors que Homebrew l'a installée, un outil qui frappe à une
/// socket morte.
///
/// Deux sortes de corrections. Celles qui ne touchent que des fichiers de
/// l'utilisateur, Cocker les fait. Celles qui exigent le mot de passe
/// administrateur, il les donne à copier : une app sans terminal ne peut pas
/// le demander honnêtement (même règle que pour l'installation de Homebrew).
enum Checkup {

    struct Finding: Identifiable, Equatable, Sendable {
        enum Kind: String, Sendable {
            case credentialHelper
            case dockerContext
            case shadowedCommands
            case systemSocket
        }

        var kind: Kind
        /// Commande à coller dans un terminal, pour les corrections qui
        /// exigent le mot de passe administrateur. `nil` : Cocker s'en charge.
        var manualCommand: String?

        var id: Kind { kind }
        var isAutomatic: Bool { manualCommand == nil }

        var title: String {
            switch kind {
            case .credentialHelper: "Logins are stored with Docker Desktop's helper"
            case .dockerContext: "Your terminal talks to another Docker engine"
            case .shadowedCommands: "Docker Desktop's commands come first in your terminal"
            case .systemSocket: "/var/run/docker.sock does not point to colima"
            }
        }

        var detail: String {
            switch kind {
            case .credentialHelper:
                "docker login and pulling private images fail once Docker Desktop is gone. Cocker switches to the macOS keychain; previous logins are not carried over, run docker login again."
            case .dockerContext:
                "The active docker context is not colima: docker commands typed in a terminal do not reach the VM Cocker runs."
            case .shadowedCommands:
                "Links left in /usr/local/bin take precedence over the Homebrew commands, and stop working once Docker Desktop is removed. Removing them needs your administrator password."
            case .systemSocket:
                "Some tools only look there (Testcontainers, some IDEs). Pointing it to colima needs your administrator password, and macOS may clear it at restart."
            }
        }
    }

    // MARK: - Inspection

    static func run(vmExists: Bool) async -> [Finding] {
        var findings: [Finding] = []

        if let data = FileManager.default.contents(atPath: dockerConfigPath),
            credentialStore(inConfig: data) == desktopCredentialStore
        {
            findings.append(Finding(kind: .credentialHelper))
        }

        if vmExists, let docker = Shell.which("docker"),
            let current = try? await Shell.run(docker, ["context", "show"]),
            current.isSuccess,
            needsContextSwitch(current: current.stdout)
        {
            findings.append(Finding(kind: .dockerContext))
        }

        let leftovers = desktopLinks(
            in: symbolicLinks(in: sharedBinDirectory),
            homebrewDockerExists: FileManager.default.isExecutableFile(
                atPath: "/opt/homebrew/bin/docker"
            )
        )
        if !leftovers.isEmpty {
            let paths = leftovers.map { sharedBinDirectory + "/" + $0 }.joined(separator: " ")
            findings.append(Finding(kind: .shadowedCommands, manualCommand: "sudo rm \(paths)"))
        }

        if vmExists,
            let destination = try? FileManager.default.destinationOfSymbolicLink(
                atPath: systemSocketPath
            ),
            socketNeedsRelink(destination: destination, colimaSocket: Colima.dockerSocketPath())
        {
            findings.append(
                Finding(
                    kind: .systemSocket,
                    manualCommand:
                        "sudo ln -sf \(Colima.dockerSocketPath()) \(systemSocketPath)"
                )
            )
        }

        return findings
    }

    // MARK: - Corrections automatiques

    static func fix(
        _ finding: Finding, onOutput: @escaping @Sendable (String) -> Void
    )
        async throws
    {
        switch finding.kind {
        case .credentialHelper:
            try await switchToKeychain(onOutput: onOutput)
        case .dockerContext:
            guard let docker = Shell.which("docker") else {
                throw Shell.Failure(command: "docker", message: "The docker CLI is not installed.")
            }
            onOutput("$ docker context use colima")
            try await Shell.runOrThrow(docker, ["context", "use", "colima"], onOutput: onOutput)
        case .shadowedCommands, .systemSocket:
            // Exigent le mot de passe administrateur : l'interface donne la
            // commande à copier, rien à faire ici.
            break
        }
    }

    /// Remplace l'assistant de Docker Desktop par celui du trousseau macOS.
    ///
    /// Une sauvegarde précède toute écriture : `config.json` porte aussi les
    /// réglages de proxy et d'autres outils, on ne le réécrit pas à l'aveugle.
    private static func switchToKeychain(
        onOutput: @escaping @Sendable (String) -> Void
    )
        async throws
    {
        if Shell.which("docker-credential-osxkeychain") == nil {
            guard let brew = Shell.which("brew") else {
                throw Shell.Failure(
                    command: "brew",
                    message: "Homebrew was not found. Install it from brew.sh first."
                )
            }
            onOutput("$ brew install docker-credential-helper")
            try await Shell.runOrThrow(
                brew,
                ["install", "docker-credential-helper"],
                environment: ["NONINTERACTIVE": "1", "HOMEBREW_NO_AUTO_UPDATE": "1"],
                onOutput: onOutput
            )
        }

        let fileManager = FileManager.default
        guard let data = fileManager.contents(atPath: dockerConfigPath) else { return }
        let updated = try configSwitchingToKeychain(data)

        let backup = dockerConfigPath + ".before-cocker"
        if fileManager.fileExists(atPath: backup) { try fileManager.removeItem(atPath: backup) }
        try fileManager.copyItem(atPath: dockerConfigPath, toPath: backup)
        onOutput("$ cp \(dockerConfigPath) \(backup)")

        try updated.write(to: URL(fileURLWithPath: dockerConfigPath), options: .atomic)
        onOutput("credsStore: \(desktopCredentialStore) → \(keychainCredentialStore)")
    }

    // MARK: - Règles
    //
    // Pures, pour être testées sans Docker Desktop ni droits particuliers.

    static let desktopCredentialStore = "desktop"
    static let keychainCredentialStore = "osxkeychain"

    static func credentialStore(inConfig data: Data) -> String? {
        let object = try? JSONSerialization.jsonObject(with: data)
        return (object as? [String: Any])?["credsStore"] as? String
    }

    static func configSwitchingToKeychain(_ data: Data) throws -> Data {
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Shell.Failure(
                command: "config.json",
                message: "The file is not a JSON object."
            )
        }
        object["credsStore"] = keychainCredentialStore
        return try JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
    }

    /// Le contexte que `colima start --activate` pose, et que Docker Desktop
    /// reprend à chacun de ses lancements.
    static func needsContextSwitch(current: String) -> Bool {
        let name = current.trimmingCharacters(in: .whitespacesAndNewlines)
        return !name.isEmpty && name != "colima"
    }

    /// Liens de Docker Desktop qui gênent.
    ///
    /// Un lien mort gêne toujours. Un lien vivant ne gêne que s'il masque un
    /// `docker` installé par Homebrew — sinon c'est le seul CLI disponible, et
    /// il parle très bien à colima.
    static func desktopLinks(
        in links: [(name: String, destination: String, isDangling: Bool)],
        homebrewDockerExists: Bool
    ) -> [String] {
        links
            .filter { $0.destination.contains("/Docker.app/") }
            .filter { $0.isDangling || homebrewDockerExists }
            .map(\.name)
            .sorted()
    }

    static func socketNeedsRelink(destination: String, colimaSocket: String) -> Bool {
        destination != colimaSocket
    }

    // MARK: - Chemins

    static var dockerConfigPath: String { NSHomeDirectory() + "/.docker/config.json" }
    static let sharedBinDirectory = "/usr/local/bin"
    static let systemSocketPath = "/var/run/docker.sock"

    private static func symbolicLinks(
        in directory: String
    ) -> [(
        name: String, destination: String, isDangling: Bool
    )] {
        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(atPath: directory) else { return [] }
        return names.compactMap { name in
            let path = directory + "/" + name
            guard let destination = try? fileManager.destinationOfSymbolicLink(atPath: path)
            else { return nil }
            // `fileExists` suit le lien : faux quand sa cible a disparu.
            return (name, destination, !fileManager.fileExists(atPath: path))
        }
    }
}
