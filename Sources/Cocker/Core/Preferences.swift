import Foundation
import Observation

/// Réglages persistés dans `UserDefaults`.
///
/// Ce sont les ressources *voulues* par l'utilisateur ; `VMStatus` décrit
/// celles réellement en vigueur. L'écart entre les deux est ce qui justifie le
/// bouton « Appliquer » des réglages.
@MainActor
@Observable
final class Preferences {

    private enum Key {
        static let cpus = "vm.cpus"
        static let memory = "vm.memoryGiB"
        static let disk = "vm.diskGiB"
        static let rosetta = "vm.rosetta"
        static let sshAgent = "vm.sshAgent"
        static let portForwarder = "vm.portForwarder"
        static let notifiesUnexpectedStop = "app.notifiesUnexpectedStop"
        static let startVMAtLaunch = "app.startVMAtLaunch"
        static let onboardingDone = "app.onboardingCompleted"
        static let showStoppedContainers = "ui.showStoppedContainers"
        static let checksForUpdates = "updates.enabled"
        static let language = "ui.language"
        static let idleSleepMode = "sleep.mode"
        static let idleSleepHours = "sleep.hours"
        static let sleepExempt = "sleep.exemptProjects"
        static let slept = "sleep.sleptProjects"
    }

    private let defaults: UserDefaults

    var desiredResources: VMResources {
        didSet {
            defaults.set(desiredResources.cpus, forKey: Key.cpus)
            defaults.set(desiredResources.memoryGiB, forKey: Key.memory)
            defaults.set(desiredResources.diskGiB, forKey: Key.disk)
        }
    }

    /// Réglages voulus au-delà des ressources. Même logique : l'écart avec
    /// `VMStatus.config` déclenche le bouton « Appliquer ».
    var desiredOptions: VMOptions {
        didSet {
            defaults.set(desiredOptions.rosetta, forKey: Key.rosetta)
            defaults.set(desiredOptions.sshAgent, forKey: Key.sshAgent)
            defaults.set(desiredOptions.portForwarder.rawValue, forKey: Key.portForwarder)
        }
    }

    /// Prévient quand la VM s'arrête sans qu'on le lui ait demandé.
    var notifiesUnexpectedStop: Bool {
        didSet { defaults.set(notifiesUnexpectedStop, forKey: Key.notifiesUnexpectedStop) }
    }

    /// Démarre la VM dès que Cocker se lance — c'est ce qui rend `docker`
    /// utilisable au login sans rien taper.
    var startVMAtLaunch: Bool {
        didSet { defaults.set(startVMAtLaunch, forKey: Key.startVMAtLaunch) }
    }

    var onboardingCompleted: Bool {
        didSet { defaults.set(onboardingCompleted, forKey: Key.onboardingDone) }
    }

    var showStoppedContainers: Bool {
        didSet { defaults.set(showStoppedContainers, forKey: Key.showStoppedContainers) }
    }

    /// La seule requête réseau que Cocker émet. Activée par défaut, mais
    /// débrayable : personne ne devrait avoir à subir un appel sortant qu'il
    /// n'a pas demandé.
    var checksForUpdates: Bool {
        didSet { defaults.set(checksForUpdates, forKey: Key.checksForUpdates) }
    }

    /// Langue de l'interface. Écrire aussi `AppleLanguages` sert aux chaînes
    /// résolues hors d'une vue, que l'environnement SwiftUI n'atteint pas.
    var language: AppLanguage {
        didSet {
            defaults.set(language.rawValue, forKey: Key.language)
            if let codes = language.preferredLanguages {
                defaults.set(codes, forKey: "AppleLanguages")
            } else {
                defaults.removeObject(forKey: "AppleLanguages")
            }
        }
    }

    /// Que faire d'un projet qui tourne sans que personne ne s'en serve.
    var idleSleepMode: IdleSleepMode {
        didSet { defaults.set(idleSleepMode.rawValue, forKey: Key.idleSleepMode) }
    }

    /// Au bout de combien d'heures sans trafic un projet est dit inactif.
    var idleSleepHours: Int {
        didSet { defaults.set(idleSleepHours, forKey: Key.idleSleepHours) }
    }

    /// Projets à ne jamais endormir, au choix de l'utilisateur.
    var sleepExemptProjects: Set<String> {
        didSet { defaults.set(sleepExemptProjects.sorted(), forKey: Key.sleepExempt) }
    }

    /// Projets que Cocker a endormis lui-même, pour pouvoir le dire.
    var sleptProjects: Set<String> {
        didSet { defaults.set(sleptProjects.sorted(), forKey: Key.slept) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        let fallback = Self.hardwareDefaults()
        let cpus = defaults.object(forKey: Key.cpus) as? Int ?? fallback.cpus
        let memory = defaults.object(forKey: Key.memory) as? Double ?? fallback.memoryGiB
        let disk = defaults.object(forKey: Key.disk) as? Int ?? fallback.diskGiB

        self.desiredResources = VMResources(cpus: cpus, memoryGiB: memory, diskGiB: disk)
        self.desiredOptions = VMOptions(
            rosetta: defaults.object(forKey: Key.rosetta) as? Bool ?? false,
            sshAgent: defaults.object(forKey: Key.sshAgent) as? Bool ?? false,
            portForwarder: defaults.string(forKey: Key.portForwarder)
                .flatMap(PortForwarder.init(rawValue:)) ?? .ssh
        )
        self.notifiesUnexpectedStop =
            defaults.object(forKey: Key.notifiesUnexpectedStop) as? Bool ?? true
        self.startVMAtLaunch = defaults.object(forKey: Key.startVMAtLaunch) as? Bool ?? true
        self.onboardingCompleted = defaults.bool(forKey: Key.onboardingDone)
        self.showStoppedContainers =
            defaults.object(forKey: Key.showStoppedContainers) as? Bool ?? true
        self.checksForUpdates = defaults.object(forKey: Key.checksForUpdates) as? Bool ?? true
        self.language =
            AppLanguage(rawValue: defaults.string(forKey: Key.language) ?? "") ?? .system
        self.idleSleepMode =
            IdleSleepMode(rawValue: defaults.string(forKey: Key.idleSleepMode) ?? "") ?? .suggest
        self.idleSleepHours = defaults.object(forKey: Key.idleSleepHours) as? Int ?? 4
        self.sleepExemptProjects = Set(defaults.stringArray(forKey: Key.sleepExempt) ?? [])
        self.sleptProjects = Set(defaults.stringArray(forKey: Key.slept) ?? [])
    }

    /// Aligne les préférences sur ce que la VM utilise déjà, pour ne pas
    /// proposer d'« appliquer » un changement que l'utilisateur n'a pas demandé.
    ///
    /// Les réglages ne sont adoptés que s'ils ont pu être lus : sans
    /// `colima.yaml`, on ne sait rien d'eux et on garde ceux de l'utilisateur.
    func adopt(_ status: VMStatus) {
        if desiredResources != status.resources { desiredResources = status.resources }
        if let options = status.config?.options, desiredOptions != options {
            desiredOptions = options
        }
    }

    /// Valeurs de départ raisonnables : la moitié de la machine, sans
    /// descendre sous un minimum utilisable.
    static func hardwareDefaults() -> VMResources {
        let cores = max(2, ProcessInfo.processInfo.processorCount / 2)
        let physicalGiB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
        let memory = max(4, (physicalGiB / 2).rounded(.down))
        return VMResources(cpus: cores, memoryGiB: memory, diskGiB: 60)
    }

    // MARK: - Bornes hautes
    //
    // Toutes déduites de la machine, jamais codées en dur : proposer un
    // curseur qui va plus loin que ce que le Mac peut donner, c'est promettre
    // une VM qui refusera de démarrer.

    static var maxCPUs: Int { max(2, ProcessInfo.processInfo.processorCount) }

    /// La mémoire physique moins ce qu'il faut laisser à macOS pour respirer.
    static var maxMemoryGiB: Double {
        let physicalGiB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
        return max(4, (physicalGiB - Self.reservedMemoryGiB).rounded(.down))
    }

    /// L'espace réellement disponible, moins une marge.
    ///
    /// `volumeAvailableCapacityForImportantUsage` est la bonne clé : elle
    /// compte ce que macOS libérerait au besoin (purgeable, iCloud), donc ce
    /// qu'on peut vraiment prendre — pas le simple `df`, plus pessimiste.
    ///
    /// L'image disque de colima est creuse : réserver 200 Gio n'en consomme
    /// pas 200 tout de suite. La borne protège malgré tout d'une promesse
    /// intenable une fois la VM remplie.
    static var maxDiskGiB: Int {
        let fallback = 200
        let home = URL(fileURLWithPath: NSHomeDirectory())

        guard
            let capacity = try? home.resourceValues(
                forKeys: [.volumeAvailableCapacityForImportantUsageKey]
            ).volumeAvailableCapacityForImportantUsage
        else { return fallback }

        let availableGiB = Int(Double(capacity) / 1_073_741_824)
        return max(Self.minimumDiskGiB, availableGiB - Self.reservedDiskGiB)
    }

    static let minimumDiskGiB = 20
    private static let reservedMemoryGiB: Double = 4
    private static let reservedDiskGiB = 20
}

/// Sort réservé aux projets inactifs.
///
/// Le défaut est de les signaler sans y toucher : la détection repose sur le
/// trafic réseau, et un faux positif qui coupe un travail en cours coûte bien
/// plus cher qu'un projet oublié qui tourne une heure de trop.
enum IdleSleepMode: String, CaseIterable, Identifiable, Sendable {
    case off, suggest, automatic

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: "Leave them alone"
        case .suggest: "Point them out"
        case .automatic: "Put them to sleep"
        }
    }
}
