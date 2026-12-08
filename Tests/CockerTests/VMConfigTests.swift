import Foundation
import Testing

@testable import Cocker

// MARK: - colima.yaml

@Suite("Configuration colima")
struct ColimaConfigTests {

    /// Extrait d'un vrai `~/.colima/default/colima.yaml`, colima 0.10.3 :
    /// commentaires, blocs imbriqués et valeurs vides compris.
    let captured = """
        # Number of CPUs to be allocated to the virtual machine.
        # Default: 2
        cpu: 6
        disk: 200
        memory: 12
        arch: aarch64
        runtime: docker
        kubernetes:
          enabled: false
          version: v1.33.4+k3s1
        network:
          address: false
          mode: shared
        # Forward the host's SSH agent to the virtual machine.
        forwardAgent: true
        docker: {}
        vmType: vz
        # Port forwarder for the virtual machine (ssh, grpc, none).
        portForwarder: grpc
        rosetta: true
        mountType: virtiofs
        cpuType: ""
        provision: null
        """

    @Test("Les réglages absents de `colima list` sont lus")
    func readsOptions() {
        let config = ColimaConfig.parse(captured)
        #expect(config.options.rosetta == true)
        #expect(config.options.sshAgent == true)
        #expect(config.options.portForwarder == .grpc)
        #expect(config.vmType == "vz")
        #expect(config.mountType == "virtiofs")
    }

    /// `network:` porte un `address: false` indenté : le lire comme une clé
    /// de premier niveau serait une erreur silencieuse.
    @Test("Les clés des blocs imbriqués sont ignorées")
    func ignoresNestedKeys() {
        let yaml = """
            network:
              forwardAgent: true
            forwardAgent: false
            """
        #expect(ColimaConfig.parse(yaml).options.sshAgent == false)
    }

    @Test("Une clé absente garde la valeur par défaut de colima")
    func fallsBackToDefaults() {
        let config = ColimaConfig.parse("cpu: 2\n")
        #expect(config.options == .default)
        #expect(config.vmType == nil)
        // Sans type déclaré, colima crée une VM vz : Rosetta reste possible.
        #expect(config.supportsRosetta)
    }

    @Test("Les commentaires en fin de ligne et les guillemets sont retirés")
    func stripsCommentsAndQuotes() {
        let config = ColimaConfig.parse("portForwarder: \"ssh\" # default\nvmType: 'qemu'\n")
        #expect(config.options.portForwarder == .ssh)
        #expect(config.vmType == "qemu")
        #expect(!config.supportsRosetta)
    }
}

// MARK: - Arguments de colima

@Suite("Arguments de colima")
struct ColimaArgumentTests {

    let resources = VMResources(cpus: 6, memoryGiB: 12, diskGiB: 200)

    /// Le bug que cette version corrige : un démarrage repassait les
    /// ressources de Cocker et échouait sur un disque plus petit que l'actuel.
    @Test("Un démarrage simple ne passe ni ressource ni réglage")
    func plainStartCarriesNothing() {
        let arguments = Colima.startArguments()
        #expect(arguments == ["start", "--profile", "default", "--activate"])
    }

    @Test("La création fixe le type de VM quand Rosetta est voulu")
    func creationPinsVMType() {
        var options = VMOptions.default
        options.rosetta = true
        let arguments = Colima.createArguments(resources: resources, options: options)
        #expect(arguments.contains("--vm-type"))
        #expect(arguments.contains("--vz-rosetta=true"))
        #expect(arguments.contains("--runtime"))
    }

    /// Un drapeau absent laisserait colima garder l'ancien réglage : décocher
    /// une case ne ferait rien.
    @Test("Appliquer passe les réglages explicitement, faux compris")
    func applyIsExplicit() {
        let arguments = Colima.applyArguments(
            resources: resources,
            options: .default,
            config: VMConfig(options: .default, vmType: "vz", mountType: nil)
        )
        #expect(arguments.contains("--ssh-agent=false"))
        #expect(arguments.contains("--vz-rosetta=false"))
        #expect(arguments.contains("grpc") == false)
        #expect(arguments.contains("ssh"))
        #expect(!arguments.contains("--vm-type"))
        #expect(arguments.contains("200"))
    }

    @Test("Rosetta n'est jamais demandé à une VM qemu")
    func applySkipsRosettaOnQemu() {
        var options = VMOptions.default
        options.rosetta = true
        let arguments = Colima.applyArguments(
            resources: resources,
            options: options,
            config: VMConfig(options: .default, vmType: "qemu", mountType: nil)
        )
        #expect(!arguments.contains { $0.hasPrefix("--vz-rosetta") })
    }
}

// MARK: - Bilan après Docker Desktop

@Suite("Bilan après Docker Desktop")
struct CheckupTests {

    /// Le `~/.docker/config.json` que Docker Desktop laisse derrière lui.
    let desktopConfig = Data(
        """
        {
            "auths": { "ghcr.io": {} },
            "credsStore": "desktop",
            "currentContext": "desktop-linux"
        }
        """.utf8
    )

    @Test("L'assistant de Docker Desktop est repéré")
    func detectsDesktopHelper() {
        #expect(Checkup.credentialStore(inConfig: desktopConfig) == "desktop")
        #expect(Checkup.credentialStore(inConfig: Data("{}".utf8)) == nil)
        #expect(Checkup.credentialStore(inConfig: Data("not json".utf8)) == nil)
    }

    @Test("Le passage au trousseau garde le reste du fichier")
    func switchKeepsOtherKeys() throws {
        let updated = try Checkup.configSwitchingToKeychain(desktopConfig)
        let object = try #require(
            try JSONSerialization.jsonObject(with: updated) as? [String: Any]
        )
        #expect(object["credsStore"] as? String == "osxkeychain")
        #expect(object["auths"] != nil)
        #expect(object["currentContext"] as? String == "desktop-linux")
    }

    @Test("Seul un contexte autre que colima demande une bascule")
    func contextSwitch() {
        #expect(Checkup.needsContextSwitch(current: "desktop-linux\n"))
        #expect(!Checkup.needsContextSwitch(current: "colima\n"))
        #expect(!Checkup.needsContextSwitch(current: ""))
    }

    let links: [(name: String, destination: String, isDangling: Bool)] = [
        ("docker", "/Applications/Docker.app/Contents/Resources/bin/docker", false),
        ("kubectl.docker", "/Applications/Docker.app/Contents/Resources/bin/kubectl", true),
        ("node", "../Cellar/node/22.0.0/bin/node", false),
    ]

    @Test("Un lien vivant ne gêne que s'il masque le docker de Homebrew")
    func liveLinksOnlyWhenShadowing() {
        #expect(Checkup.desktopLinks(in: links, homebrewDockerExists: false) == ["kubectl.docker"])
        #expect(
            Checkup.desktopLinks(in: links, homebrewDockerExists: true)
                == ["docker", "kubectl.docker"]
        )
    }

    @Test("La socket système n'est à refaire que si elle vise autre chose")
    func systemSocket() {
        let colima = "/Users/me/.colima/default/docker.sock"
        #expect(
            Checkup.socketNeedsRelink(
                destination: "/Users/me/.docker/run/docker.sock", colimaSocket: colima))
        #expect(!Checkup.socketNeedsRelink(destination: colima, colimaSocket: colima))
    }
}
