import AppKit
import Foundation

/// Ouvre le terminal de l'utilisateur sur une commande.
///
/// On passe par un fichier `.command` plutôt que par AppleScript : macOS
/// l'ouvre dans le terminal par défaut, quel qu'il soit, et sans demander
/// l'autorisation de piloter une autre application.
@MainActor
enum Terminal {

    /// Un shell interactif dans le conteneur : bash s'il existe, sh sinon.
    static func openShell(in container: Container) throws {
        guard let docker = Shell.which("docker") else {
            throw Shell.Failure(command: "docker", message: "The docker CLI is not installed.")
        }
        let pickShell = "command -v bash >/dev/null 2>&1 && exec bash || exec sh"
        try run(
            """
            export DOCKER_HOST=\(quoted("unix://" + Colima.dockerSocketPath()))
            exec \(quoted(docker)) exec -it \(quoted(container.id)) sh -c \(quoted(pickShell))
            """,
            name: container.name
        )
    }

    /// Un terminal posé dans le dossier d'un projet.
    static func open(directory: String) throws {
        try run(
            """
            cd \(quoted(directory)) || exit 1
            exec "${SHELL:-/bin/zsh}" -l
            """,
            name: (directory as NSString).lastPathComponent
        )
    }

    private static func run(_ script: String, name: String) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Cocker")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let safeName = name.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "-" }
        let file = folder.appendingPathComponent(String(safeName) + ".command")
        try ("#!/bin/sh\nclear\n" + script + "\n").write(
            to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)

        NSWorkspace.shared.open(file)
    }

    /// Entre apostrophes, la seule chose à échapper est l'apostrophe.
    private static func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
