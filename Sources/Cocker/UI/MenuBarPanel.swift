import SwiftUI

/// Le panneau déroulant de la barre de menus : tout le quotidien tient ici.
struct MenuBarPanel: View {
    @Environment(AppState.self) private var state
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.locale) private var locale

    /// Ce que l'utilisateur a plié ou déplié à la main. Sans choix de sa
    /// part, un projet entièrement arrêté reste plié : il n'a rien à montrer.
    @State private var collapseOverrides: [String: Bool] = [:]
    /// Conteneurs dont le diagnostic est déplié.
    @State private var expandedDiagnoses: Set<String> = []
    @AppStorage(SettingsTab.storageKey) private var settingsTab: SettingsTab = .resources

    /// Le panneau garde toujours la même taille.
    ///
    /// La fenêtre d'un `MenuBarExtra` grandit avec son contenu mais ne
    /// rétrécit pas : une liste qui se vide laissait un grand trou transparent
    /// au-dessus du panneau. Une hauteur constante supprime le problème à la
    /// racine, et donne au passage un panneau qui ne saute pas sous la souris
    /// quand un conteneur apparaît.
    static let panelSize = CGSize(width: 380, height: 540)

    var body: some View {
        VStack(spacing: 0) {
            header

            Divider()

            content
                .frame(maxHeight: .infinity)

            Divider()

            footer
        }
        .frame(width: Self.panelSize.width, height: Self.panelSize.height)
        .onAppear { state.isPanelVisible = true }
        .onDisappear { state.isPanelVisible = false }
    }

    // MARK: - En-tête

    private var header: some View {
        VStack(spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Cocker")
                    .font(.headline)

                // L'interrupteur dit déjà « en marche » : le texte ne sert
                // qu'à ce qu'il ne dit pas.
                Group {
                    if state.vm.state.isUsable {
                        Text("\(state.runningContainerCount) on watch")
                    } else {
                        Text(key: state.vm.state.label)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                Spacer()

                powerSwitch
            }

            if state.vm.state.isUsable {
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                    UsageGauge(
                        label: "Memory",
                        fraction: memoryFraction,
                        detail: usageDetail(
                            used: state.memoryUsedBytes, allocatedGiB: state.vm.resources.memoryGiB)
                    )
                    UsageGauge(
                        label: "Disk",
                        fraction: diskFraction,
                        detail: usageDetail(
                            used: state.diskUsage?.totalBytes,
                            allocatedGiB: Double(state.vm.resources.diskGiB))
                    )
                }
            }

            if let operation = state.runningOperation {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(
                        verbatim: String(
                            format: localized(operation.key, locale),
                            operation.argument ?? ""
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Spacer()
                }
            }

            if let error = state.lastError {
                ErrorBanner(message: error) { state.dismissError() }
            }

            // Pendant un démarrage, l'alerte n'a plus d'objet : on est déjà
            // en train d'y répondre.
            if state.unexpectedStopDate != nil, !state.vm.state.isUsable, !state.isBusy {
                ErrorBanner(
                    message: localized(
                        "Docker stopped without going through Cocker, maybe while the Mac was asleep. Wake Cocker up to start it again.",
                        locale
                    )
                ) { state.acknowledgeUnexpectedStop() }
            }

            if !state.findings.isEmpty, !state.needsOnboarding {
                HStack {
                    Button {
                        settingsTab = .checkup
                        NSApplication.shared.activate(ignoringOtherApps: true)
                        openSettings()
                    } label: {
                        Label("Docker Desktop left a few things behind", systemImage: "stethoscope")
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                    Spacer()
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    /// Un interrupteur, comme le Wi-Fi ou le Bluetooth dans la barre de
    /// menus : c'est le geste que macOS a déjà appris à tout le monde.
    private var powerSwitch: some View {
        Toggle(
            isOn: Binding(
                get: { state.vm.state == .running || state.vm.state == .starting },
                set: { _ in Task { await state.toggleVM() } }
            )
        ) {
            Text(verbatim: "Docker")
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .labelsHidden()
        .disabled(state.isBusy || state.needsOnboarding)
        .help(state.vm.state.isUsable ? "Back to the basket" : "Wake Cocker up")
    }

    // MARK: - Corps

    @ViewBuilder
    private var content: some View {
        if state.needsOnboarding {
            EmptyStateView(
                systemImage: "shippingbox",
                title: DogTalk.Label.notTrained,
                message: onboardingMessage,
                actionTitle: "Train him"
            ) {
                open(WindowID.onboarding)
            }
        } else if !state.vm.state.isUsable {
            EmptyStateView(
                systemImage: "moon.zzz",
                title: DogTalk.Label.idle,
                message: "Wake him up to see your containers again.",
                actionTitle: state.isBusy ? nil : "Wake Cocker up"
            ) {
                Task { await state.startVM() }
            }
        } else if visibleGroups.isEmpty {
            EmptyStateView(
                systemImage: "tray",
                title: DogTalk.Label.emptyKennel,
                message: state.preferences.showStoppedContainers
                    ? "Start a stack with `docker compose up` and Cocker will watch it here."
                    : "Nothing running. Stopped containers are hidden."
            )
        } else {
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(visibleGroups) { group in
                        groupSection(group)
                    }
                }
                .padding(10)
            }
        }
    }

    private var onboardingMessage: String {
        let missing = state.missingRequiredTools.map(\.kind.displayName)
        if missing.isEmpty {
            return localized("Only the Docker virtual machine is left to create.", locale)
        }
        return String(format: localized("Missing: %@", locale), missing.joined(separator: ", "))
    }

    /// Les groupes filtrés selon la préférence « afficher les conteneurs
    /// arrêtés », ceux qui tournent en premier : un projet éteint n'a pas à
    /// pousser hors de l'écran ceux qui travaillent.
    private var visibleGroups: [ContainerGroup] {
        let groups: [ContainerGroup]
        if state.preferences.showStoppedContainers {
            groups = state.groups
        } else {
            groups = state.groups.compactMap { group in
                let running = group.containers.filter { $0.state.isRunning }
                guard !running.isEmpty else { return nil }
                return ContainerGroup(name: group.name, containers: running)
            }
        }

        // `state.groups` est déjà trié par nom ; on ne fait que partitionner,
        // ce qui garde cet ordre à l'intérieur de chaque moitié.
        return groups.filter(\.isRunning) + groups.filter { !$0.isRunning }
    }

    @ViewBuilder
    private func groupSection(_ group: ContainerGroup) -> some View {
        let isCollapsed = collapseOverrides[group.name] ?? !group.isRunning

        // Un bloc par projet, posé sur le fond translucide : c'est la
        // grammaire des menus de macOS (Centre de contrôle, Wi-Fi), et ça
        // donne au panneau une profondeur qu'une liste continue n'a pas.
        VStack(spacing: 0) {
            GroupHeader(
                group: group,
                isCollapsed: isCollapsed,
                onToggleCollapse: { collapseOverrides[group.name] = !isCollapsed }
            )

            if !isCollapsed {
                ForEach(group.containers) { container in
                    let diagnosis = state.diagnosis(
                        for: container, isInRunningGroup: group.isRunning)
                    let isExpanded = diagnosis != nil && expandedDiagnoses.contains(container.id)

                    ContainerRow(
                        container: container,
                        diagnosis: diagnosis,
                        isExpanded: isExpanded,
                        onToggleDiagnosis: {
                            if isExpanded {
                                expandedDiagnoses.remove(container.id)
                            } else {
                                expandedDiagnoses.insert(container.id)
                            }
                        }
                    )

                    if isExpanded, let diagnosis {
                        DiagnosisCard(container: container, diagnosis: diagnosis)
                    }
                }
            }
        }
        .padding(4)
        .background(
            Color.primary.opacity(group.isRunning ? 0.06 : 0.03),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
    }

    // MARK: - Pied

    private var footer: some View {
        HStack(spacing: 10) {
            Spacer()

            Button {
                NSApplication.shared.activate(ignoringOtherApps: true)
                openSettings()
            } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel(Text("Settings"))
            .help("Resources, startup, housekeeping")

            Menu {
                Button("Setup assistant…") { open(WindowID.onboarding) }
                Button("Refresh now") { Task { await state.refresh() } }
                Divider()
                Button("About Cocker") { open(WindowID.about) }
                Button("Quit Cocker") { NSApplication.shared.terminate(nil) }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    // MARK: - Utilitaires

    /// Une app sans icône dans le Dock ne passe pas au premier plan toute
    /// seule : il faut l'activer pour que la fenêtre s'affiche devant.
    private func open(_ id: String) {
        NSApplication.shared.activate(ignoringOtherApps: true)
        openWindow(id: id)
    }

    private static let bytesPerGiB = 1_073_741_824.0

    private var memoryFraction: Double? {
        guard let used = state.memoryUsedBytes, state.vm.resources.memoryGiB > 0 else { return nil }
        return Double(used) / (state.vm.resources.memoryGiB * Self.bytesPerGiB)
    }

    private var diskFraction: Double? {
        guard let usage = state.diskUsage, state.vm.resources.diskGiB > 0 else { return nil }
        return Double(usage.totalBytes) / (Double(state.vm.resources.diskGiB) * Self.bytesPerGiB)
    }

    /// « 4,8 / 12 Gio » : ce qui est occupé, puis ce qui est alloué, dans la
    /// même unité. La valeur allouée seule ne dit rien de l'état de la machine.
    ///
    /// Sous un dixième de gibioctet on passe en mébioctets : « 0 / 12 Gio »
    /// ressemble à une panne plus qu'à une mesure.
    private func usageDetail(used: Int64?, allocatedGiB: Double) -> String {
        let allocated = number(allocatedGiB)
        guard let used else {
            return "\(allocated) \(localized("GiB allocated", locale))"
        }

        let gib = localized("GiB", locale)
        let usedGiB = Double(used) / Self.bytesPerGiB
        if usedGiB < 0.1 {
            let mib = (Double(used) / 1_048_576).rounded()
            return "\(number(mib)) \(localized("MiB", locale)) / \(allocated) \(gib)"
        }
        return "\(number(usedGiB)) / \(allocated) \(gib)"
    }

    private func number(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...1)).locale(locale))
    }
}

// MARK: - En-tête de projet

/// Un intertitre, pas une carte : le nom du projet en petit, et le reste
/// seulement quand il apprend quelque chose.
private struct GroupHeader: View {
    @Environment(AppState.self) private var state
    @Environment(\.locale) private var locale

    var group: ContainerGroup
    var isCollapsed: Bool
    var onToggleCollapse: () -> Void

    @State private var isHovered = false

    /// « 3/8 » n'a d'intérêt que si le projet n'est lancé qu'en partie :
    /// entièrement lancé ou entièrement arrêté, le compte ne dit rien de plus
    /// que la liste. Il reste neutre — un conteneur d'initialisation sorti
    /// proprement suffit à le faire apparaître, et ce n'est pas une alerte.
    private var isPartial: Bool {
        group.isRunning && group.runningCount < group.containers.count
    }

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onToggleCollapse) {
                HStack(spacing: 4) {
                    Image(systemName: symbolName)
                        .font(.system(size: 11))
                        .foregroundStyle(
                            group.isRunning ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary)
                        )
                        .frame(width: 16)

                    Text(key: group.displayName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(group.isRunning ? .primary : .secondary)
                        .lineLimit(1)

                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .bold))
                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                        .foregroundStyle(.tertiary)

                    if isPartial {
                        Text(verbatim: "\(group.runningCount)/\(group.containers.count)")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                    }

                    if let hint {
                        Text(hint)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let usage = state.usage(of: group) {
                Text(usageText(usage))
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            // Un projet Compose se pilote en bloc ; un conteneur isolé non.
            // Un projet arrêté montre toujours son bouton : replié, c'est la
            // seule chose qu'on puisse vouloir en faire.
            if !group.isLoose, isHovered || !group.isRunning {
                Button {
                    Task { await state.perform(group.isRunning ? .stop : .start, on: group) }
                } label: {
                    Image(systemName: group.isRunning ? "stop.fill" : "play.fill")
                        .font(.caption2)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .disabled(state.isBusy)
                .help(group.isRunning ? "Stop the project" : "Start the project")
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 26)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .contextMenu { menu }
    }

    /// La seule icône de la liste : elle dit d'un coup d'œil si le projet
    /// tourne (teintée), dort (lune) ou n'est qu'un vrac de conteneurs isolés.
    private var symbolName: String {
        if state.isAsleep(group) { return "moon.zzz.fill" }
        return group.isLoose ? "shippingbox.fill" : "square.stack.3d.up.fill"
    }

    /// Ce que Cocker a remarqué sur ce projet : il dort, ou il devrait.
    private var hint: String? {
        if state.isAsleep(group) { return localized("asleep", locale) }
        guard let idle = state.idleDuration(of: group) else { return nil }
        return String(format: localized("idle for %lld h", locale), Int(idle / 3_600))
    }

    /// « 2,1 Gio » — et le processeur seulement quand il travaille vraiment.
    private func usageText(_ usage: ContainerStats) -> String {
        let memory = ByteSize.compact(usage.memoryBytes, locale: locale)
        guard let cpu = usage.cpuPercent, cpu >= 10 else { return memory }
        return "\(Int(cpu.rounded())) % · \(memory)"
    }

    @ViewBuilder
    private var menu: some View {
        if !group.isLoose {
            Button(group.isRunning ? "Stop the project" : "Start the project") {
                Task { await state.perform(group.isRunning ? .stop : .start, on: group) }
            }
            .disabled(state.isBusy)

            if group.isRunning {
                Button("Restart the project") {
                    Task { await state.perform(.restart, on: group) }
                }
                .disabled(state.isBusy)
            }
        }

        if let directory = state.directory(of: group) {
            Divider()
            Button("Show in Finder") { state.revealInFinder(directory) }
            Button("Open in Terminal") { state.openTerminal(at: directory) }
        }

        if !group.isLoose, state.preferences.idleSleepMode != .off {
            Divider()
            if group.containers.contains(where: \.isLikelyProxy) {
                // Dit plutôt que caché : sinon on cherche pourquoi ce
                // projet-là n'est jamais proposé à la mise en veille.
                Text("Never put to sleep: it runs a reverse proxy")
            } else {
                Toggle(
                    "Never put to sleep",
                    isOn: Binding(
                        get: { state.preferences.sleepExemptProjects.contains(group.name) },
                        set: { state.setExemptFromSleep($0, for: group) }
                    )
                )
            }
        }
    }
}

// MARK: - Ligne de conteneur

private struct ContainerRow: View {
    @Environment(AppState.self) private var state
    @Environment(\.openWindow) private var openWindow
    @Environment(\.locale) private var locale

    var container: Container
    /// Ce qui cloche, quand quelque chose cloche.
    var diagnosis: Diagnosis?
    var isExpanded: Bool
    var onToggleDiagnosis: () -> Void

    @State private var isHovered = false

    private var routes: [Route] { state.routes(for: container) }

    var body: some View {
        HStack(spacing: 6) {
            // La colonne existe toujours, la pastille seulement quand quelque
            // chose cloche : huit points verts d'affilée n'apprennent rien.
            ZStack {
                if let alert = alertColor {
                    StatusDot(color: alert, isPulsing: container.state == .restarting)
                }
            }
            .frame(width: 16)

            Text(container.displayName)
                .font(.system(size: 13))
                .foregroundStyle(container.state.isRunning ? .primary : .tertiary)
                .lineLimit(1)
                .layoutPriority(2)

            if let note {
                if diagnosis != nil {
                    // Ce qui cloche passe avant tout le reste de la ligne.
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .layoutPriority(5)
                } else {
                    // Entière ou pas du tout : « platef…d-fees » ne renseigne
                    // personne. Le repli de taille nulle est ce qui empêche
                    // la note de réclamer sa largeur avant le nom et l'accès.
                    ViewThatFits(in: .horizontal) {
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .fixedSize()
                        Color.clear.frame(width: 0, height: 0)
                    }
                }
            }

            if diagnosis != nil {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .foregroundStyle(.tertiary)
            }

            Spacer(minLength: 4)

            access
                .layoutPriority(1)

            // Largeur garantie : sans ça, une adresse longue pousse la mémoire
            // hors de la ligne et la colonne se troue.
            Group {
                if isHovered {
                    actions
                } else {
                    consumption
                }
            }
            .fixedSize()
            .layoutPriority(4)
        }
        .padding(.horizontal, 6)
        .frame(height: 28)
        .contentShape(Rectangle())
        .background(
            isHovered ? Color.primary.opacity(0.08) : .clear,
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .onHover { isHovered = $0 }
        .onTapGesture { if diagnosis != nil { onToggleDiagnosis() } }
        .help(details)
        .contextMenu { menu }
    }

    private var alertColor: Color? {
        if let diagnosis {
            // Il tourne encore, mal — ou il a été coupé sans avoir planté :
            // ce n'est pas la même urgence qu'une panne.
            return container.state.isRunning || !diagnosis.isSevere ? .orange : .red
        }
        switch container.state {
        case .paused: return .yellow
        case .dead: return .red
        default: return nil
        }
    }

    /// Ce qui mérite d'être dit à côté du nom : ce qui cloche, sinon l'image
    /// quand elle n'est pas celle que Compose a construite pour le service.
    private var note: String? {
        if let diagnosis { return localized(diagnosis.summary, locale) }

        switch container.state {
        case .restarting, .paused, .dead, .created, .removing:
            return localized(container.state.label, locale)
        case .running, .exited, .unknown:
            break
        }

        // Une image sans étiquette n'a qu'une empreinte : illisible. Le nom du
        // conteneur, lui, départage les `compose run` d'un même service.
        if container.image.hasPrefix("sha256:") {
            return container.name == container.displayName ? nil : container.name
        }
        return isImageObvious ? nil : container.image
    }

    /// `projet-service` : Compose nomme ainsi les images qu'il construit, et
    /// le répéter sous chaque ligne ne dit rien de plus que le nom.
    private var isImageObvious: Bool {
        guard let project = container.project, let service = container.service else { return false }
        let name = container.image.split(separator: ":").first.map(String.init) ?? container.image
        return name == "\(project)-\(service)" || name == "\(project)_\(service)"
    }

    /// Le détail complet reste à portée de survol.
    /// `status` vient de docker et reste tel quel, c'est sa sortie brute.
    private var details: String {
        let status =
            container.status.isEmpty
            ? localized(container.state.label, locale)
            : container.status
        return "\(container.image) · \(status)"
    }

    /// Par où on entre : le nom servi par le reverse proxy s'il y en a un,
    /// sinon les ports publiés. C'est le geste le plus fréquent, donc il
    /// reste en place au survol, à côté des actions.
    @ViewBuilder
    private var access: some View {
        if let route = routes.first {
            HStack(spacing: 4) {
                Button {
                    if let url = route.url { NSWorkspace.shared.open(url) }
                } label: {
                    Text(verbatim: route.display)
                        .font(.system(size: 12))
                        .foregroundStyle(.tint)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .buttonStyle(.plain)
                .help("Open \(route.display)")

                if routes.count > 1 {
                    Text(verbatim: "+\(routes.count - 1)")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
            }
        } else if !container.ports.isEmpty {
            HStack(spacing: 6) {
                ForEach(container.ports.prefix(2)) { port in
                    Button {
                        if let url = port.localURL { NSWorkspace.shared.open(url) }
                    } label: {
                        Text(verbatim: ":\(port.hostPort)")
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(
                                container.state.isRunning && port.isWebLikely
                                    ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                    }
                    .buttonStyle(.plain)
                    .disabled(!container.state.isRunning || !port.isWebLikely)
                    .help("Open http://localhost:\(port.hostPort)")
                }
                if container.ports.count > 2 {
                    Text(verbatim: "+\(container.ports.count - 2)")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    /// Ce que le conteneur prend à la machine. La mémoire toujours ; le
    /// processeur seulement quand il chauffe, et alors en couleur.
    @ViewBuilder
    private var consumption: some View {
        if let stats = state.stats[container.id] {
            HStack(spacing: 6) {
                if let cpu = stats.cpuPercent, cpu >= 50 {
                    Text(verbatim: "\(Int(cpu.rounded())) %")
                        .foregroundStyle(.orange)
                }
                Text(verbatim: ByteSize.compact(stats.memoryBytes, locale: locale))
                    .foregroundStyle(.tertiary)
                    .frame(minWidth: 50, alignment: .trailing)
            }
            .font(.system(size: 12))
            .monospacedDigit()
            .lineLimit(1)
        }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Button {
                Task {
                    await state.perform(container.state.isRunning ? .stop : .start, on: container)
                }
            } label: {
                Image(systemName: container.state.isRunning ? "stop.fill" : "play.fill")
            }
            .help(container.state.isRunning ? "Stop" : "Start")

            Button {
                Task { await state.perform(.restart, on: container) }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .disabled(!container.state.isRunning)
            .help("Restart")

            Button {
                state.openShell(in: container)
            } label: {
                Image(systemName: "terminal")
            }
            .disabled(!container.state.isRunning)
            .help("Open a shell")

            Button(action: openLogs) {
                Image(systemName: "text.alignleft")
            }
            .help("View logs")
        }
        .font(.caption)
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .disabled(state.isBusy)
        .padding(.leading, 4)
    }

    private func openLogs() {
        NSApplication.shared.activate(ignoringOtherApps: true)
        openWindow(id: WindowID.logs, value: container.id)
    }

    @ViewBuilder
    private var menu: some View {
        ForEach(routes.prefix(5)) { route in
            Button("Open \(route.display)") {
                if let url = route.url { NSWorkspace.shared.open(url) }
            }
        }
        if container.state.isRunning {
            ForEach(container.ports.filter(\.isWebLikely).prefix(5)) { port in
                Button("Open localhost:\(String(port.hostPort))") {
                    if let url = port.localURL { NSWorkspace.shared.open(url) }
                }
            }
        }

        // Un séparateur en tête de menu ne sépare rien.
        if !routes.isEmpty
            || (container.state.isRunning && container.ports.contains(where: \.isWebLikely))
        {
            Divider()
        }

        Button("Open a shell") { state.openShell(in: container) }
            .disabled(!container.state.isRunning)
        Button("View logs", action: openLogs)

        Divider()

        if let link = state.databaseLink(for: container) {
            Button("Copy connection URL") { state.copy(link) }
        }
        Button("Copy name") { state.copy(container.name) }

        Divider()

        Button(container.state.isRunning ? "Stop" : "Start") {
            Task { await state.perform(container.state.isRunning ? .stop : .start, on: container) }
        }
        .disabled(state.isBusy)
        Button("Restart") {
            Task { await state.perform(.restart, on: container) }
        }
        .disabled(state.isBusy || !container.state.isRunning)
    }
}

// MARK: - Diagnostic

/// Ce qui s'est passé, en une phrase, puis ce que le conteneur a dit en
/// dernier : de quoi comprendre sans ouvrir un terminal.
private struct DiagnosisCard: View {
    @Environment(AppState.self) private var state
    @Environment(\.openWindow) private var openWindow
    @Environment(\.locale) private var locale

    var container: Container
    var diagnosis: Diagnosis

    @State private var lines: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(explanation)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if !quoted.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(quoted.enumerated()), id: \.offset) { _, line in
                        Text(verbatim: line)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .padding(6)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 5))
            }

            HStack(spacing: 12) {
                Button(container.state.isRunning ? "Restart" : "Start") {
                    Task {
                        await state.perform(
                            container.state.isRunning ? .restart : .start, on: container)
                    }
                }
                .disabled(state.isBusy)

                Button("View logs") {
                    NSApplication.shared.activate(ignoringOtherApps: true)
                    openWindow(id: WindowID.logs, value: container.id)
                }
            }
            .buttonStyle(.link)
            .font(.caption)
        }
        .padding(.leading, 28)
        .padding(.trailing, 8)
        .padding(.top, 2)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: container.id) { lines = await state.logTail(for: container, lines: 4) }
    }

    /// Le texte de docker quand il y en a un, sinon les dernières lignes
    /// écrites par le conteneur.
    private var quoted: [String] {
        if let verbatim = diagnosis.verbatim, !verbatim.isEmpty {
            return verbatim.split(separator: "\n").suffix(4).map(String.init)
        }
        return lines
    }

    /// Les phrases contiennent du code entre accents graves : on les rend
    /// comme tel plutôt que d'afficher la ponctuation.
    private var explanation: AttributedString {
        let text = String(
            format: localized(diagnosis.explanation, locale),
            arguments: diagnosis.arguments.map { $0 as CVarArg }
        )
        return (try? AttributedString(markdown: text)) ?? AttributedString(text)
    }
}
