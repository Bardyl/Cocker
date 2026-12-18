import AppKit
import Foundation
import Observation
import SwiftUI

/// Le cerveau de l'app : sonde l'environnement, garde l'état courant et
/// exécute les actions demandées par l'interface.
@MainActor
@Observable
final class AppState {

    // MARK: - État observable

    private(set) var tools: [Tool] = []
    private(set) var vm: VMStatus = .unknown
    private(set) var groups: [ContainerGroup] = []
    private(set) var diskUsage: DiskUsage?
    /// Mémoire occupée par les conteneurs. `nil` tant qu'on ne l'a pas lue.
    private(set) var memoryUsedBytes: Int64?
    /// Consommation de chaque conteneur en marche, par id.
    private(set) var stats: [String: ContainerStats] = [:]
    /// Ce que `docker inspect` sait de chaque conteneur, par id.
    private(set) var details: [String: ContainerDetails] = [:]

    /// Opération longue en cours (démarrage, installation…). Non nil = l'UI
    /// verrouille les boutons qui pourraient entrer en conflit.
    ///
    /// On garde la clé de traduction et son argument plutôt que le texte
    /// final : la langue peut changer pendant l'opération.
    struct Operation: Equatable, Sendable {
        var key: String
        var argument: String?

        init(_ key: String, _ argument: String? = nil) {
            self.key = key
            self.argument = argument
        }
    }

    private(set) var runningOperation: Operation?

    /// Moment où la VM s'est arrêtée sans que Cocker l'ait demandé. Remis à
    /// `nil` dès qu'elle repart ou que l'utilisateur a pris note.
    private(set) var unexpectedStopDate: Date?

    /// Ce que Docker Desktop a laissé derrière lui. Voir `Checkup`.
    private(set) var findings: [Checkup.Finding] = []
    private(set) var lastError: String?
    private(set) var log: [LogLine] = []

    /// Le panneau de la barre de menus est-il ouvert ? Rafraîchir vite ne sert
    /// à rien quand personne ne regarde.
    var isPanelVisible = false {
        didSet { if isPanelVisible { Task { await refresh() } } }
    }

    let preferences: Preferences
    let updater = Updater()

    // MARK: - Dérivés

    var missingRequiredTools: [Tool] {
        tools.filter { $0.kind.isRequired && !$0.isInstalled }
    }

    var missingOptionalTools: [Tool] {
        tools.filter { !$0.kind.isRequired && !$0.isInstalled }
    }

    /// Installés mais invisibles du CLI docker : un lien les répare.
    var unlinkedTools: [Tool] {
        tools.filter(\.needsLinking)
    }

    /// Y a-t-il quelque chose à installer ou à réparer ?
    var hasToolWork: Bool {
        !missingRequiredTools.isEmpty || !missingOptionalTools.isEmpty || !unlinkedTools.isEmpty
    }

    /// L'onboarding s'impose tant que l'essentiel manque, ou que la VM n'a
    /// jamais été créée.
    var needsOnboarding: Bool {
        !missingRequiredTools.isEmpty || vm.state == .missing || vm.state == .notCreated
    }

    var allContainers: [Container] {
        groups.flatMap(\.containers)
    }

    var runningContainerCount: Int {
        allContainers.filter { $0.state.isRunning }.count
    }

    // MARK: - Ce qu'on sait des conteneurs

    /// Mémoire et processeur d'un projet : la somme de ses conteneurs.
    func usage(of group: ContainerGroup) -> ContainerStats? {
        let known = group.containers.compactMap { stats[$0.id] }
        guard !known.isEmpty else { return nil }
        let cpu = known.compactMap(\.cpuPercent)
        return ContainerStats(
            memoryBytes: known.reduce(0) { $0 + $1.memoryBytes },
            cpuPercent: cpu.isEmpty ? nil : cpu.reduce(0, +)
        )
    }

    func diagnosis(for container: Container, isInRunningGroup: Bool) -> Diagnosis? {
        Diagnosis.diagnose(
            container,
            details: details[container.id],
            isInRunningGroup: isInRunningGroup,
            vmMemoryGiB: vm.resources.memoryGiB
        )
    }

    func routes(for container: Container) -> [Route] {
        guard container.state.isRunning else { return [] }
        return details[container.id]?.routes ?? []
    }

    func databaseLink(for container: Container) -> String? {
        guard container.state.isRunning, let env = details[container.id]?.env else { return nil }
        return DatabaseLink.url(for: container, env: env)
    }

    /// Dossier du `compose.yaml` d'un projet, s'il existe encore sur le disque.
    func directory(of group: ContainerGroup) -> String? {
        group.containers
            .compactMap { details[$0.id]?.workingDirectory }
            .first { FileManager.default.fileExists(atPath: $0) }
    }

    // MARK: - Projets inactifs

    /// Un projet qu'on n'endort jamais : l'utilisateur l'a dit, ou il porte
    /// un reverse proxy dont les autres dépendent.
    func isExemptFromSleep(_ group: ContainerGroup) -> Bool {
        group.isLoose
            || preferences.sleepExemptProjects.contains(group.name)
            || group.containers.contains(where: \.isLikelyProxy)
    }

    /// Depuis combien de temps ce projet tourne pour rien — `nil` tant que le
    /// seuil choisi n'est pas atteint.
    func idleDuration(of group: ContainerGroup) -> TimeInterval? {
        guard preferences.idleSleepMode != .off, group.isRunning, !isExemptFromSleep(group),
            let idle = usageHistory.idleDuration(of: group.name, at: Date()),
            idle >= TimeInterval(preferences.idleSleepHours) * 3_600
        else { return nil }
        return idle
    }

    /// Cocker l'a-t-il endormi lui-même ?
    func isAsleep(_ group: ContainerGroup) -> Bool {
        !group.isRunning && preferences.sleptProjects.contains(group.name)
    }

    /// Les réglages diffèrent-ils de ce que la VM applique réellement ?
    var hasPendingResourceChange: Bool {
        guard vm.state.exists else { return false }
        if vm.resources != preferences.desiredResources { return true }
        guard let config = vm.config else { return false }

        var desired = preferences.desiredOptions
        // Rosetta est hors de portée d'une VM qemu : l'écart ne se résoudrait
        // jamais, le bouton « Appliquer » resterait affiché pour rien.
        if !config.supportsRosetta { desired.rosetta = config.options.rosetta }
        return desired != config.options
    }

    /// Plus petit disque qu'on peut demander : colima refuse de réduire celui
    /// d'une VM existante.
    var minimumDiskGiB: Int {
        vm.state.exists ? vm.resources.diskGiB : Preferences.minimumDiskGiB
    }

    var isBusy: Bool { runningOperation != nil }

    // MARK: - Cycle de vie

    private var pollingTask: Task<Void, Never>?

    @ObservationIgnored private var usageHistory = UsageHistory()
    @ObservationIgnored private var lastStatsDate: Date?
    /// Empreinte de la liste pour laquelle `details` a été lu.
    @ObservationIgnored private var detailsSignature = ""

    init(preferences: Preferences = Preferences()) {
        self.preferences = preferences
    }

    /// Faux tant que les réglages n'ont pas été alignés sur la VM réelle.
    ///
    /// Les réglages enregistrés datent peut-être d'une autre VM, ou la VM a été
    /// modifiée en ligne de commande depuis : au premier regard, c'est la VM
    /// qui a raison. Un écart qui n'aurait pas été appliqué avant de quitter
    /// Cocker n'a pas de valeur à survivre au relancement — c'est même lui qui
    /// faisait échouer le démarrage avec un disque plus petit que l'actuel.
    private var hasAdoptedVMSettings = false

    private var wakeObserver: NSObjectProtocol?

    /// Premier sondage, puis boucle de rafraîchissement.
    func start() {
        guard pollingTask == nil else { return }

        // Une VM peut mourir pendant la veille du Mac. Sans ce signal, le
        // panneau garderait « En marche » jusqu'au prochain sondage.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.handleWake() }
        }
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()

                // La décision ne se prend qu'au premier tour : sinon, arrêter
                // Docker depuis le panneau le verrait redémarrer aussitôt.
                if !self.hasAttemptedAutoStart {
                    let shouldStart = self.preferences.startVMAtLaunch && self.canAutoStartVM
                    self.hasAttemptedAutoStart = true
                    if shouldStart { await self.startVM() }
                }

                await self.updater.checkQuietlyIfDue(
                    enabled: self.preferences.checksForUpdates
                )

                try? await Task.sleep(for: self.pollingInterval)
            }
        }
    }

    func stop() {
        pollingTask?.cancel()
        pollingTask = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        wakeObserver = nil
    }

    /// Au réveil, l'hyperviseur met quelques secondes à reprendre : un sondage
    /// immédiat verrait encore l'ancien état.
    private func handleWake() async {
        try? await Task.sleep(for: .seconds(5))
        lastVMProbe = nil
        await refresh()
    }

    /// Vrai dès que la question « faut-il démarrer la VM ? » a été tranchée,
    /// que la réponse ait été oui ou non.
    private var hasAttemptedAutoStart = false

    /// Trois rythmes, selon ce qu'il y a à voir.
    ///
    /// Panneau ouvert, on regarde les conteneurs bouger. Panneau fermé mais VM
    /// en marche, seul le compteur de l'icône dépend du sondage. VM à l'arrêt,
    /// plus rien ne peut changer sans une action — soit ici, soit dans un
    /// terminal, et une minute de retard n'a alors aucune conséquence.
    private var pollingInterval: Duration {
        if isPanelVisible { return .seconds(3) }
        return vm.state.isUsable ? .seconds(15) : .seconds(60)
    }

    private var canAutoStartVM: Bool {
        !isBusy && vm.state == .stopped && !needsOnboarding
    }

    // MARK: - Sondage

    // Trois cadences, parce que les trois sondages n'ont ni le même coût ni
    // le même rythme de changement. Mesures faites sur cette machine :
    //   outils        ~0,40 s  (dont `colima version` à 0,23 s)  — change à
    //                          l'installation, donc jamais en pratique
    //   état de la VM  0,10 s  — change quand on démarre ou arrête
    //   conteneurs     0,01 s  — change tout le temps, c'est ce qu'on regarde
    private var lastToolProbe: Date?
    private var lastVMProbe: Date?
    private static let vmProbeInterval: TimeInterval = 10

    func refreshTools() async {
        tools = await Toolchain.probe()
        lastToolProbe = Date()
        // Même rythme que les outils, pour la même raison : ce que Docker
        // Desktop laisse derrière lui ne bouge pas tout seul.
        await refreshFindings()
    }

    func refreshFindings() async {
        findings = await Checkup.run(vmExists: vm.state.exists)
    }

    private func isStale(_ date: Date?, _ interval: TimeInterval) -> Bool {
        date.map { Date().timeIntervalSince($0) > interval } ?? true
    }

    /// Force le prochain sondage à repartir de zéro, quel que soit le cache.
    private func invalidateProbes() {
        lastToolProbe = nil
        lastVMProbe = nil
    }

    func refresh() async {
        // Les outils ne s'installent pas tout seuls : on les sonde au
        // lancement, après chaque opération, et quand l'assistant s'ouvre.
        // Le faire périodiquement coûtait 0,40 s de processus par minute pour
        // constater qu'il ne s'était rien passé.
        if lastToolProbe == nil { await refreshTools() }

        // Pendant une manœuvre, l'état affiché est celui qu'on a posé
        // volontairement (« Démarrage… »). colima dirait encore « Arrêté »
        // pendant la minute que prend le réveil : le sondage attendra.
        if runningOperation == nil, isStale(lastVMProbe, Self.vmProbeInterval) {
            let previous = vm.state
            vm = await Colima.status()
            lastVMProbe = Date()
            noticeStateChange(from: previous)

            if !hasAdoptedVMSettings, vm.state.exists {
                preferences.adopt(vm)
                hasAdoptedVMSettings = true
            }
        }

        // Une VM à l'arrêt n'a pas de démon à interroger.
        guard vm.state.isUsable else {
            // Pendant un démarrage ou un arrêt, on garde la dernière liste
            // connue : la vider ferait s'effondrer le panneau d'un coup, et
            // l'utilisateur préfère voir ce qui est en train de s'éteindre.
            if !vm.state.isBusy {
                groups = []
                diskUsage = nil
                forgetInsight()
            }
            // Une erreur docker n'a plus de sens sans démon en face : la
            // laisser affichée ferait passer un arrêt volontaire pour une panne.
            lastError = nil
            return
        }

        // colima annonce la VM debout quelques secondes avant que le démon
        // docker écoute. L'interroger maintenant ne renseignerait sur rien.
        guard Docker.isSocketAvailable else {
            lastError = nil
            return
        }

        do {
            groups = Docker.group(try await Docker.containers())
            lastError = nil
        } catch {
            groups = []
            // Un démon injoignable pendant une manœuvre, ce n'est pas une
            // panne : c'est la course entre le sondage et la VM. Le reste,
            // en revanche, mérite d'être montré tel quel.
            let isTransient =
                vm.state.isBusy
                || runningOperation != nil
                || Docker.isDaemonUnreachable(error.localizedDescription)
            lastError = isTransient ? nil : error.localizedDescription
        }

        await refreshDetailsIfNeeded()

        // Le calcul d'espace disque est lent : seulement quand on regarde.
        if isPanelVisible {
            diskUsage = try? await Docker.diskUsage()
        }
        if isStale(lastStatsDate, statsInterval) {
            await sampleStats()
        }
        forgetWokenProjects()
        await sleepIdleProjects()
    }

    /// Occupation disque et mémoire, à la demande.
    ///
    /// L'onglet Entretien a besoin du disque et s'ouvre sans que le panneau le
    /// soit.
    func refreshUsage() async {
        guard vm.state.isUsable else {
            diskUsage = nil
            forgetInsight()
            return
        }
        diskUsage = try? await Docker.diskUsage()
        await sampleStats()
    }

    /// Panneau ouvert, on regarde les chiffres bouger. Fermé, un relevé par
    /// minute suffit à dater la dernière activité d'un projet — et il ne sert
    /// à rien si l'utilisateur a renoncé à la mise en veille.
    private var statsInterval: TimeInterval {
        if isPanelVisible { return 5 }
        return preferences.idleSleepMode == .off ? .infinity : 60
    }

    private func sampleStats() async {
        let running = allContainers.filter { $0.state.isRunning }
        guard let samples = try? await Docker.stats(for: running.map(\.id)) else { return }

        var projects: [String: String] = [:]
        for container in running {
            if let project = container.project, !project.isEmpty {
                projects[container.id] = project
            }
        }

        stats = usageHistory.ingest(samples, projects: projects, at: Date())
        memoryUsedBytes = samples.reduce(0) { $0 + $1.memoryBytes }
        lastStatsDate = Date()
    }

    /// `docker inspect` ne change que quand un conteneur change d'état : on
    /// ne le relit qu'à ce moment-là.
    private func refreshDetailsIfNeeded() async {
        let all = allContainers
        let signature =
            all
            .map { "\($0.id):\($0.state.rawValue):\($0.isUnhealthy)" }
            .joined(separator: ",")
        guard signature != detailsSignature else { return }

        if let fresh = try? await Docker.details(for: all.map(\.id)) {
            details = fresh
            detailsSignature = signature
        }
    }

    private func forgetInsight() {
        memoryUsedBytes = nil
        stats = [:]
        details = [:]
        detailsSignature = ""
        lastStatsDate = nil
        usageHistory.reset()
    }

    /// Un projet relancé — d'ici ou d'un terminal — ne dort plus.
    private func forgetWokenProjects() {
        let stillAsleep = preferences.sleptProjects.filter { name in
            groups.contains { $0.name == name && !$0.isRunning }
        }
        if stillAsleep != preferences.sleptProjects { preferences.sleptProjects = stillAsleep }
    }

    /// Endort un projet inactif, si l'utilisateur l'a demandé.
    ///
    /// Un seul à la fois : `perform` rafraîchit en sortant, ce qui repasse
    /// ici pour le suivant.
    private func sleepIdleProjects() async {
        guard preferences.idleSleepMode == .automatic, runningOperation == nil,
            let group = groups.first(where: { idleDuration(of: $0) != nil })
        else { return }

        // Posé avant l'arrêt : s'il échoue, on ne réessaie pas en boucle.
        usageHistory.touch(group.name, at: Date())
        preferences.sleptProjects.insert(group.name)
        appendLog("Putting \(group.name) to sleep: no traffic for \(preferences.idleSleepHours) h.")

        let locale = preferences.language.locale
        let hours = preferences.idleSleepHours
        let name = group.name
        Task {
            await Notifier.post(
                title: String(format: localized("%@ is asleep", locale), name),
                body: String(
                    format: localized(
                        "No traffic for %lld hours, so Cocker stopped it. Wake it up from the panel.",
                        locale),
                    hours),
                identifier: "cocker.sleep." + name
            )
        }
        await perform(.stop, on: group)
    }

    /// Repère un arrêt que Cocker n'a pas provoqué.
    ///
    /// Les arrêts voulus passent par une opération qui pose d'abord l'état
    /// « Arrêt… » : le sondage ne voit alors jamais « En marche » suivi
    /// d'« Arrêté ». Ce qui reste, c'est une VM tuée pendant la veille, un
    /// plantage, ou un `colima stop` tapé dans un terminal.
    private func noticeStateChange(from previous: VMState) {
        if vm.state.isUsable {
            unexpectedStopDate = nil
            return
        }
        guard previous == .running, vm.state == .stopped else { return }

        unexpectedStopDate = Date()
        appendLog("The VM stopped without going through Cocker.", isError: true)

        guard preferences.notifiesUnexpectedStop else { return }
        let locale = preferences.language.locale
        Task {
            await Notifier.post(
                title: localized("Docker has stopped", locale),
                body: localized(
                    "The colima VM stopped without going through Cocker. Open Cocker to start it again.",
                    locale
                )
            )
        }
    }

    func acknowledgeUnexpectedStop() { unexpectedStopDate = nil }

    // MARK: - Journal

    struct LogLine: Identifiable, Sendable {
        let id = UUID()
        var text: String
        var isError: Bool = false
    }

    func appendLog(_ text: String, isError: Bool = false) {
        log.append(LogLine(text: text, isError: isError))
        trimLog()
    }

    /// Une installation Homebrew crache des milliers de lignes : on garde la
    /// fin, c'est là que se trouve l'erreur éventuelle.
    private func trimLog() {
        if log.count > Self.logLineLimit {
            log.removeFirst(log.count - Self.logLineLimit)
        }
    }

    private static let logLineLimit = 500

    func clearLog() { log.removeAll() }

    // MARK: - Actions

    /// Enveloppe commune : marque l'opération, capture l'erreur, rafraîchit.
    private func perform(_ operation: Operation, _ body: () async throws -> Void) async {
        guard runningOperation == nil else { return }
        runningOperation = operation
        lastError = nil
        // Filet de sécurité : une annulation ne doit pas laisser l'interface
        // verrouillée sur une opération fantôme.
        defer { runningOperation = nil }

        // Vide le tampon pendant que l'opération tourne : le journal avance
        // sous les yeux de l'utilisateur sans coûter un saut d'acteur par ligne.
        let drain = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                self?.drainPendingLines()
            }
        }

        do {
            try await body()
        } catch {
            lastError = error.localizedDescription
            appendLog(error.localizedDescription, isError: true)
        }

        drain.cancel()
        drainPendingLines()

        // L'opération est terminée avant le rafraîchissement, pas après :
        // sinon le sondage se croirait encore en pleine manœuvre et sauterait
        // la lecture de l'état, laissant l'affichage figé sur « Démarrage… ».
        runningOperation = nil

        // Une opération vient de changer l'état de la machine : aucun cache
        // de sondage n'est plus fiable.
        invalidateProbes()
        await refresh()
    }

    /// Tampon des lignes en attente d'affichage.
    ///
    /// `brew install` crache des milliers de lignes en quelques secondes. Une
    /// tâche `@MainActor` par ligne, c'était autant de sauts d'acteur et
    /// autant d'invalidations SwiftUI — pour du texte que personne ne lit
    /// ligne à ligne. On accumule hors acteur et on vide périodiquement.
    private let pendingLines = PendingLines()

    /// Collecte les lignes d'un processus depuis n'importe quel thread.
    private nonisolated func logCollector() -> @Sendable (String) -> Void {
        { [pendingLines] line in pendingLines.append(line) }
    }

    /// Déverse le tampon dans le journal, en un seul lot.
    private func drainPendingLines() {
        let lines = pendingLines.drain()
        guard !lines.isEmpty else { return }
        for line in lines {
            log.append(LogLine(text: line))
        }
        trimLog()
    }

    func startVM() async {
        unexpectedStopDate = nil
        let isCreation = !vm.state.exists
        await perform(Operation(DogTalk.Operation.start)) {
            vm.state = .starting
            if isCreation {
                try await Colima.create(
                    resources: preferences.desiredResources,
                    options: preferences.desiredOptions,
                    onOutput: logCollector()
                )
                hasAdoptedVMSettings = false
            } else {
                try await Colima.start(onOutput: logCollector())
            }
        }
    }

    func stopVM() async {
        await perform(Operation(DogTalk.Operation.stop)) {
            vm.state = .stopping
            try await Colima.stop(onOutput: logCollector())
        }
    }

    func toggleVM() async {
        switch vm.state {
        case .running: await stopVM()
        case .stopped, .notCreated: await startVM()
        default: break
        }
    }

    /// Applique de nouvelles ressources et de nouveaux réglages : colima exige
    /// un cycle complet.
    func applyResources() async {
        let current = vm
        await perform(Operation(DogTalk.Operation.resize)) {
            appendLog("Restarting the VM to apply the new resources.")
            // Posé avant l'arrêt : sans lui, le sondage qui suit un échec à
            // mi-parcours prendrait l'arrêt pour une panne.
            vm.state = .stopping
            try await Colima.apply(
                resources: preferences.desiredResources,
                options: preferences.desiredOptions,
                current: current,
                onOutput: logCollector()
            )
            // colima a réécrit sa configuration : on relit la vérité.
            hasAdoptedVMSettings = false
        }
    }

    /// Corrige ce que Docker Desktop a laissé, quand Cocker en a le droit.
    func fix(_ finding: Checkup.Finding) async {
        guard finding.isAutomatic else { return }
        await perform(Operation(DogTalk.Operation.tidyingDesktop)) {
            try await Checkup.fix(finding, onOutput: logCollector())
        }
        await refreshFindings()
    }

    func install(_ kind: Tool.Kind) async {
        await perform(Operation(DogTalk.Operation.installOne, kind.displayName)) {
            try await Toolchain.install(kind, onOutput: logCollector())
        }
    }

    func link(_ kind: Tool.Kind) async {
        await perform(Operation(DogTalk.Operation.linkOne, kind.displayName)) {
            try Toolchain.linkPlugin(kind, onOutput: logCollector())
        }
    }

    /// Installe tout ce qui manque et répare ce qui est mal branché.
    func installAllMissing() async {
        let toInstall = (missingRequiredTools + missingOptionalTools)
            .map(\.kind)
            .filter { $0.formula != nil }
        let toLink = unlinkedTools.map(\.kind)

        await perform(Operation(DogTalk.Operation.installAll)) {
            for kind in toInstall {
                try await Toolchain.install(kind, onOutput: logCollector())
            }
            for kind in toLink {
                try Toolchain.linkPlugin(kind, onOutput: logCollector())
            }
        }
    }

    func perform(_ action: Docker.Action, on container: Container) async {
        await perform(Operation(action.label + " %@", container.displayName)) {
            try await Docker.perform(action, on: container.id)
        }
    }

    func perform(_ action: Docker.Action, on group: ContainerGroup) async {
        await perform(Operation(action.label + " %@", group.displayName)) {
            try await Docker.perform(action, on: group)
        }
    }

    /// Les dernières lignes écrites par un conteneur, pour un diagnostic.
    func logTail(for container: Container, lines: Int = 6) async -> [String] {
        guard let text = try? await Docker.logs(for: container.id, lines: lines * 3) else {
            return []
        }
        return
            text
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .suffix(lines)
            .map { String($0) }
    }

    // MARK: - Gestes du quotidien

    func openShell(in container: Container) {
        do { try Terminal.openShell(in: container) } catch {
            lastError = error.localizedDescription
        }
    }

    func openTerminal(at directory: String) {
        do { try Terminal.open(directory: directory) } catch {
            lastError = error.localizedDescription
        }
    }

    func revealInFinder(_ directory: String) {
        NSWorkspace.shared.open(URL(fileURLWithPath: directory, isDirectory: true))
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func setExemptFromSleep(_ isExempt: Bool, for group: ContainerGroup) {
        if isExempt {
            preferences.sleepExemptProjects.insert(group.name)
        } else {
            preferences.sleepExemptProjects.remove(group.name)
        }
    }

    func logs(for container: Container) async -> String {
        do {
            return try await Docker.logs(for: container.id)
        } catch {
            return error.localizedDescription
        }
    }

    func prune(includeVolumes: Bool) async {
        await perform(Operation(DogTalk.Operation.cleaning)) {
            try await Docker.prune(includeVolumes: includeVolumes, onOutput: logCollector())
        }
    }

    func dismissError() { lastError = nil }
}
