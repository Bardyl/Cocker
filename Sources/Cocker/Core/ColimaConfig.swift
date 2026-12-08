import Foundation

/// Lecture du fichier de configuration de colima.
///
/// `colima list --json` rapporte les ressources mais rien du reste : ni
/// Rosetta, ni l'agent SSH, ni le transfert de ports, ni le type de VM. Le
/// fichier `~/.colima/<profil>/colima.yaml` est la seule source de vérité pour
/// ces réglages, et colima le réécrit à chaque `start` (`--save-config`, actif
/// par défaut).
enum ColimaConfig {

    static func path(profile: String = Colima.profile) -> String {
        NSHomeDirectory() + "/.colima/\(profile)/colima.yaml"
    }

    /// `nil` quand le fichier n'existe pas : la VM n'a jamais été créée.
    static func read(profile: String = Colima.profile) -> VMConfig? {
        guard let text = try? String(contentsOfFile: path(profile: profile), encoding: .utf8)
        else { return nil }
        return parse(text)
    }

    /// Ne lit que les clés de premier niveau dont Cocker a besoin.
    ///
    /// Pas de bibliothèque YAML : ces clés sont des scalaires simples, écrits
    /// par colima lui-même, toujours en début de ligne. Un analyseur complet
    /// serait une dépendance pour cinq lignes.
    static func parse(_ text: String) -> VMConfig {
        var values: [String: String] = [:]
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            // Une clé indentée appartient à un bloc imbriqué (`network:`,
            // `docker:`…) : ce n'est pas celle qu'on cherche.
            guard let first = rawLine.first, first != " ", first != "\t", first != "#" else {
                continue
            }
            guard let colon = rawLine.firstIndex(of: ":") else { continue }
            let key = rawLine[..<colon].trimmingCharacters(in: .whitespaces)
            var value = String(rawLine[rawLine.index(after: colon)...])
            if let hash = value.firstIndex(of: "#") { value = String(value[..<hash]) }
            value = value.trimmingCharacters(in: .whitespaces)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            values[key] = value
        }

        func bool(_ key: String) -> Bool? {
            switch values[key]?.lowercased() {
            case "true": true
            case "false": false
            default: nil
            }
        }

        func string(_ key: String) -> String? {
            guard let value = values[key], !value.isEmpty else { return nil }
            return value
        }

        var options = VMOptions.default
        options.rosetta = bool("rosetta") ?? options.rosetta
        options.sshAgent = bool("forwardAgent") ?? options.sshAgent
        options.portForwarder =
            string("portForwarder").flatMap(PortForwarder.init(rawValue:)) ?? options.portForwarder

        return VMConfig(
            options: options,
            vmType: string("vmType"),
            mountType: string("mountType")
        )
    }
}

/// Réglages de la VM que l'utilisateur pilote, en plus des ressources.
///
/// Comme les ressources, ils ne s'appliquent qu'au prix d'un redémarrage :
/// ils passent par le même bouton « Appliquer ».
struct VMOptions: Equatable, Sendable {
    /// Émulation x86 par Rosetta. Exige une VM de type `vz`.
    var rosetta: Bool = false
    /// Relaie l'agent SSH du Mac dans la VM, à `/run/host-services/ssh-auth.sock`.
    var sshAgent: Bool = false
    var portForwarder: PortForwarder = .ssh

    static let `default` = VMOptions()

    /// Chemin de l'agent relayé, tel qu'un conteneur doit le monter.
    static let sshAgentSocket = "/run/host-services/ssh-auth.sock"
}

/// Mécanisme qui publie les ports des conteneurs sur le Mac.
enum PortForwarder: String, CaseIterable, Sendable, Identifiable {
    /// Le défaut de colima : stable, TCP et IPv4 seulement.
    case ssh
    /// Plus rapide, TCP et UDP, IPv4 et IPv6 — mais marqué expérimental.
    case grpc

    var id: String { rawValue }

    var label: String {
        switch self {
        case .ssh: "SSH (default)"
        case .grpc: "gRPC (experimental)"
        }
    }
}

/// Ce que colima applique vraiment, lu dans son fichier de configuration.
struct VMConfig: Equatable, Sendable {
    var options: VMOptions
    /// `vz` ou `qemu`. Fixé à la création, colima refuse d'en changer ensuite.
    var vmType: String?
    /// `virtiofs`, `sshfs` ou `9p`. Informatif.
    var mountType: String?

    /// Rosetta n'existe que sur une VM `vz`. Une VM sans type déclaré est
    /// créée en `vz` par les versions récentes de colima.
    var supportsRosetta: Bool { (vmType ?? "vz") == "vz" }
}
