import Foundation
import Testing

@testable import Cocker

@Suite("Sortie d'un processus")
struct ShellOutputTests {

    /// La fin du processus et la lecture de son tuyau arrivent sur deux fils
    /// différents : un morceau lu mais pas encore rangé au moment de rendre
    /// le résultat disparaissait, et avec lui quelques conteneurs de la liste.
    @Test("Aucune ligne ne se perd, même quand le processus finit aussitôt")
    func keepsEveryLine() async throws {
        for _ in 0..<150 {
            let result = try await Shell.run("/usr/bin/seq", ["1", "20000"])
            #expect(result.stdout.split(separator: "\n").count == 20_000)
        }
    }

    @Test("Un caractère coupé entre deux lectures ne fait pas perdre le morceau")
    func survivesSplitCharacters() async throws {
        // 40 000 « é » : deux octets chacun, donc des coupures au milieu.
        let result = try await Shell.run(
            "/usr/bin/perl", ["-e", "print \"\\xc3\\xa9\" x 40000, \"\\n\""])
        #expect(result.stdout.unicodeScalars.filter { $0 == "é" }.count == 40_000)
    }

    /// `colima start` laisse des démons derrière lui, qui héritent du tuyau.
    /// Attendre la fin de fichier, c'est attendre qu'ils meurent.
    @Test("Un petit-fils qui garde le tuyau ouvert ne bloque pas le retour")
    func doesNotWaitForGrandchildren() async throws {
        let started = Date()
        let result = try await Shell.run(
            "/bin/sh", ["-c", "echo before; (sleep 20 &) ; echo after"])

        #expect(result.stdout == "before\nafter\n")
        #expect(Date().timeIntervalSince(started) < 5)
    }

    @Test("Les lignes arrivent au fil de l'eau, dans l'ordre, sans doublon")
    func streamsLinesInOrder() async throws {
        let seen = PendingLines()
        let result = try await Shell.run(
            "/bin/sh", ["-c", "for i in 1 2 3; do echo line $i; sleep 0.1; done; printf tail"],
            onOutput: { seen.append($0) }
        )

        #expect(seen.drain() == ["line 1", "line 2", "line 3", "tail"])
        #expect(result.stdout == "line 1\nline 2\nline 3\ntail")
    }

    @Test("La sortie d'erreur est lue elle aussi jusqu'au bout")
    func readsStandardError() async throws {
        let result = try await Shell.run(
            "/bin/sh", ["-c", "/usr/bin/seq 1 20000 >&2; exit 3"])

        #expect(result.exitCode == 3)
        #expect(result.stderr.split(separator: "\n").count == 20_000)
    }
}
