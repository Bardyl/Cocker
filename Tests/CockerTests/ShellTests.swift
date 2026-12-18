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
}
