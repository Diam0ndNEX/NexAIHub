import SwiftUI

/// One look at the whole setup, and one button to bring it up.
struct HomeView: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var services: ServiceStore
    @EnvironmentObject private var system: SystemMonitor
    @EnvironmentObject private var speed: ModelSpeedStore
    @EnvironmentObject private var laptop: LaptopStore
    @EnvironmentObject private var commands: CommandStore
    @EnvironmentObject private var events: EventsStore
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var terminal: TerminalStore

    var body: some View {
        NavigationStack {
            Page {
                if connection.linkState.isConnected {
                    CoreCard()
                    StackCard()
                } else {
                    OfflineCard()
                }
            } trailing: {
                if connection.linkState.isConnected {
                    if laptop.bridgeTooOld { oldBridge }
                    if laptop.onlyLooks {
                        Notice(level: "info", text: "This device may only look. Another of your devices can change that, in Settings > Security.").nexCard()
                    }
                    UpdatesHomeCard()
                }
                ForEach(settings.homeCards) { card in
                    switch card {
                    case .tools: if connection.linkState.isConnected, !laptop.onlyLooks { ToolsCard() }
                    case .problems: if connection.linkState.isConnected, !laptop.problems.isEmpty { ProblemsCard() }
                    case .terminals: if connection.linkState.isConnected { TerminalsCard() }
                    case .pinned: if connection.linkState.isConnected, !settings.pinnedCommands.isEmpty { PinnedCommandsCard() }
                    case .recent: RecentCard()
                    }
                }
            }
            .navigationTitle(connection.activeConnection?.name ?? "NexCore")
            .modifier(RootToolbar())
            .refreshable {
                await connection.probe()
                await services.refresh()
                await laptop.refreshAll()
            }
        }
        .onAppear {
            services.addConsumer()
            system.addConsumer()
            speed.addConsumer()
            Task {
                await laptop.refreshStack()
                if commands.commands.isEmpty { await commands.refresh() }
                if laptop.status?.terminalEnabled == true { await terminal.refresh() }
            }
        }
        .onDisappear {
            services.removeConsumer()
            system.removeConsumer()
            speed.removeConsumer()
        }
        .onChange(of: events.eventVersion) { _, _ in
            Task {
                await laptop.refreshTimeline()
                await laptop.refreshChecks()
            }
        }
    }

    private var oldBridge: some View {
        VStack(alignment: .leading, spacing: Spacing.sm) {
            CardHeader(title: "Update the laptop side")
            Text("The bridge on your laptop is older than this app, so the new buttons can't work yet. Open Settings > Updates and update Nex Bridge.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .nexCard()
    }
}

// MARK: - Core

/// Three rings around the model: video memory, RAM and GPU load.
private struct CoreCard: View {
    @EnvironmentObject private var services: ServiceStore
    @EnvironmentObject private var system: SystemMonitor
    @EnvironmentObject private var speed: ModelSpeedStore
    @EnvironmentObject private var router: AppRouter

    private var model: ServiceInfo? {
        let candidates = services.services.filter { $0.port == 8080 || $0.id == "basalt" }
        return candidates.first(where: \.running) ?? candidates.first
    }

    private var state: String {
        guard let model else { return services.services.isEmpty ? "unknown" : "stopped" }
        return model.state ?? (model.running ? "ready" : "stopped")
    }

    private var headline: String {
        switch state {
        case "ready": "Ready"
        case "loading", "starting": "Loading"
        case "crashed": "Crashed"
        case "stopped": "Off"
        default: "–"
        }
    }

    private var caption: String {
        if ["loading", "starting"].contains(state), let elapsed = model?.stateElapsedS {
            return "\(Int(elapsed)) s"
        }
        if state == "ready", let tps = speed.latest?.tgTps {
            return String(format: "%.0f tok/s", tps)
        }
        return model.map { Format.shortName($0.name) } ?? ""
    }

    private var rings: [CoreDial.Ring] {
        let sample = system.latest
        let gpu = sample?.gpu
        return [
            .init(name: "Video memory", short: "VRAM",
                  value: ratio(gpu?.vramUsedMb, gpu?.vramTotalMb),
                  text: Format.gigabytes(gpu?.vramUsedMb), strength: 1),
            .init(name: "RAM", short: "RAM",
                  value: ratio(sample?.ramUsedMb, sample?.ramTotalMb),
                  text: "\(Format.gigabytes(sample?.ramAvailableMb)) free", strength: 0.7),
            .init(name: "GPU load", short: "GPU",
                  value: (gpu?.utilPct ?? 0) / 100,
                  text: gpu?.tempC.map { String(format: "%.0f °C", $0) } ?? "–", strength: 0.45),
        ]
    }

    private func ratio(_ part: Double?, _ whole: Double?) -> Double {
        guard let part, let whole, whole > 0 else { return 0 }
        return part / whole
    }

    var body: some View {
        Button { router.tab = .monitor } label: {
            VStack(spacing: Spacing.lg) {
                CoreDial(rings: rings, headline: headline, caption: caption, state: state)
                    .frame(maxWidth: 260)
                    .padding(.top, Spacing.xs)
                HStack(alignment: .top) {
                    ForEach(rings) { ring in
                        VStack(spacing: 4) {
                            HStack(spacing: 5) {
                                Circle().fill(Theme.accent.opacity(ring.strength))
                                    .frame(width: 7, height: 7)
                                Text(ring.short).foregroundStyle(.secondary)
                            }
                            .font(.caption)
                            Text(ring.text)
                                .font(.subheadline.weight(.semibold))
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                if let sample = system.latest { NumbersStrip(sample: sample) }
                if let name = model?.details?.model, state == "ready" {
                    Text(name)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity)
            .nexCard()
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Model \(headline) \(caption). "
            + rings.map { "\($0.name) \($0.text)" }.joined(separator: ", "))
        .accessibilityHint("Opens Monitor")
    }
}

/// The other numbers of the laptop, each only when it is known.
private struct NumbersStrip: View {
    let sample: SystemSample

    private struct Number: Identifiable {
        var id: String
        var icon: String
        var text: String
        var tint: Color = .secondary
    }

    private var numbers: [Number] {
        var all: [Number] = []
        if let battery = sample.battery, let percent = battery.percent {
            let low = percent < 20 && battery.onAc != true
            all.append(Number(id: "Battery", icon: battery.onAc == true ? "battery.100percent.bolt" : low ? "battery.25percent" : "battery.75percent",
                              text: String(format: "%.0f %%", percent), tint: low ? Theme.danger : .secondary))
        }
        if let cpu = sample.cpuPct { all.append(Number(id: "CPU", icon: "cpu", text: String(format: "%.0f %%", cpu))) }
        if let watts = sample.powerW { all.append(Number(id: "Power", icon: "bolt", text: String(format: "%.0f W", watts))) }
        if let free = sample.disk?.freeGb {
            all.append(Number(id: "Free space", icon: "internaldrive", text: String(format: "%.0f GB", free), tint: free < 20 ? Theme.warning : .secondary))
        }
        return all
    }

    var body: some View {
        if !numbers.isEmpty {
            HStack(spacing: Spacing.xs) {
                ForEach(numbers) { number in
                    Label(number.text, systemImage: number.icon)
                        .labelStyle(.titleAndIcon)
                        .foregroundStyle(number.tint)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel("\(number.id) \(number.text)")
                }
            }
            .font(.caption.weight(.medium))
            .monospacedDigit()
            .padding(.vertical, Spacing.xs)
            .background(Theme.raised.opacity(0.6), in: Capsule())
        }
    }
}

/// Everything that has its own page, one tap away.
private struct ToolsCard: View {
    @EnvironmentObject private var router: AppRouter

    private struct Tool: Identifiable {
        var id: String
        var icon: String
        var tint: Color
        var open: () -> Void
    }

    private var tools: [Tool] {
        [
            Tool(id: "Files", icon: "folder.fill", tint: Theme.blue) { router.showLaptopFiles = true },
            Tool(id: "Screen", icon: "display", tint: Theme.violet) { router.showScreen = true },
            Tool(id: "Projects", icon: "arrow.triangle.branch", tint: Theme.teal) { router.showProjects = true },
            Tool(id: "Terminal", icon: "terminal.fill", tint: Theme.accent) {
                router.tab = .run
                router.terminalDraft = ""
            },
            Tool(id: "Battery", icon: "battery.75percent", tint: Theme.success) { router.inside = InsideStart(page: .battery) },
            Tool(id: "Days", icon: "calendar", tint: Theme.blue) { router.inside = InsideStart(page: .days) },
            Tool(id: "Apps", icon: "macwindow.on.rectangle", tint: Theme.violet) { router.inside = InsideStart(page: .apps) },
            Tool(id: "Power", icon: "sun.max.fill", tint: Theme.amber) { router.inside = InsideStart(page: .display) },
            Tool(id: "Backups", icon: "archivebox.fill", tint: Theme.teal) { router.showKeeps = true },
            Tool(id: "Programs", icon: "square.stack.3d.up.fill", tint: Theme.rose) { router.inside = InsideStart(page: .programs) },
            Tool(id: "Logs", icon: "doc.text.magnifyingglass", tint: Theme.amber) { router.showLogSearch = true },
            Tool(id: "Inside", icon: "laptopcomputer", tint: Theme.blue) { router.inside = InsideStart(page: nil) },
        ]
    }

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Spacing.xs), count: 4), spacing: Spacing.md) {
            ForEach(tools) { tool in
                Button(action: tool.open) {
                    VStack(spacing: 7) {
                        IconTile(icon: tool.icon, tint: tool.tint, size: 50)
                        Text(tool.id).font(.caption.weight(.medium)).lineLimit(1).minimumScaleFactor(0.8)
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .nexCard()
    }
}

struct CoreDial: View {
    struct Ring: Identifiable {
        var name: String
        var short: String
        var value: Double
        var text: String
        var strength: Double
        var id: String { short }
    }

    let rings: [Ring]
    let headline: String
    let caption: String
    let state: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var turning = false

    private var busy: Bool { ["loading", "starting", "stopping", "restarting"].contains(state) }
    private var alive: Bool { state == "ready" || busy }

    var body: some View {
        GeometryReader { geo in
            let side = min(geo.size.width, geo.size.height)
            let line = side * 0.055
            ZStack {
                Circle()
                    .fill(RadialGradient(colors: [Theme.accent.opacity(alive ? 0.22 : 0), .clear],
                                         center: .center, startRadius: 0, endRadius: side * 0.42))
                ForEach(Array(rings.enumerated()), id: \.element.id) { index, ring in
                    let inset = CGFloat(index) * line * 1.55 + line / 2
                    Circle()
                        .inset(by: inset)
                        .stroke(Theme.raised, lineWidth: line)
                    // Nothing measured: an empty ring, not a dot.
                    if ring.value > 0 {
                        Circle()
                            .inset(by: inset)
                            .trim(from: 0, to: min(1, max(0.004, ring.value)))
                            .stroke(alive ? Theme.accent.opacity(ring.strength) : Color.secondary.opacity(0.5),
                                    style: StrokeStyle(lineWidth: line, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                }
                if busy {
                    Circle()
                        .inset(by: line * 4.9)
                        .trim(from: 0, to: 0.22)
                        .stroke(Theme.accent, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(turning ? 360 : 0))
                        .animation(reduceMotion ? nil
                                   : .linear(duration: 1.3).repeatForever(autoreverses: false),
                                   value: turning)
                        .onAppear { turning = true }
                        .onDisappear { turning = false }
                }
                VStack(spacing: 2) {
                    Text(headline)
                        .font(.system(size: side * 0.115, weight: .semibold).width(.expanded))
                    Text(caption)
                        .font(.system(size: side * 0.062, weight: .medium))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .frame(width: side * 0.48)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .animation(Motion.standardSpring, value: rings.map(\.value))
        }
        .aspectRatio(1, contentMode: .fit)
    }
}

// MARK: - Start / stop everything

/// The chain from this phone to the model, and the button for all of it.
struct StackCard: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var services: ServiceStore
    @EnvironmentObject private var laptop: LaptopStore
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var toaster: Toaster
    @State private var confirmStop = false
    @State private var sending = false

    private var included: [ServiceInfo] {
        let ids = (laptop.stack?.services ?? []).filter(\.included).map(\.id)
        return ids.compactMap { id in services.services.first { $0.id == id } }
    }

    private var running: Int { included.filter(\.running).count }

    private var title: String {
        if let stack = laptop.stack, stack.running {
            return stack.action == "stop" ? "Stopping everything" : "Starting everything"
        }
        if included.isEmpty { return "Services" }
        if running == included.count { return "Everything is running" }
        return running == 0 ? "Everything is off" : "\(running) of \(included.count) running"
    }

    private var latency: String {
        if case .connected(_, let ms) = connection.linkState { return "\(ms) ms" }
        return "–"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.md) {
            CardHeader(title: title)
            chain
            if let stack = laptop.stack, stack.running || (stack.ok == false && running < included.count) {
                steps(stack)
            }
            buttons
        }
        .nexCard()
        .confirmationDialog("Stop everything?", isPresented: $confirmStop,
                            titleVisibility: .visible) {
            Button("Stop everything", role: .destructive) { run("stop") }
        } message: {
            Text("The model and the Hermes services shut down, and whatever they are working on is lost.")
        }
    }

    private var chain: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 0) {
                node("Bridge", icon: "laptopcomputer", state: "ready", detail: latency) {
                    router.openService("bridge")
                }
                ForEach(included) { service in
                    let state = service.state ?? (service.running ? "ready" : "stopped")
                    Capsule()
                        .fill(service.running ? Theme.accent : Theme.raised)
                        .frame(width: 22, height: 3)
                        .padding(.top, 23)
                    node(Format.shortName(service.name), icon: ServiceIcon.name(for: service),
                         state: state, detail: ServiceIcon.word(for: state)) {
                        router.openService(service.id)
                    }
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
    }

    private func node(_ name: String, icon: String, state: String, detail: String,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(state == "stopped" ? Color.secondary : Theme.color(for: state))
                    .frame(width: 48, height: 48)
                    .background(Theme.raised, in: Circle())
                Text(name)
                    .font(.caption.weight(.medium))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .frame(width: 76)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(name), \(detail)")
    }

    private func steps(_ stack: StackState) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            ForEach(stack.steps) { step in
                HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                    StateDot(state: step.state)
                    Text(Format.shortName(step.name)).font(.subheadline)
                    Spacer(minLength: Spacing.xs)
                    Text(step.message ?? "")
                        .font(.caption)
                        .foregroundStyle(step.state == "failed" ? Theme.danger : Color.secondary)
                        .multilineTextAlignment(.trailing)
                }
            }
        }
    }

    @ViewBuilder
    private var buttons: some View {
        if laptop.stack?.running == true {
            Button("Skip the rest") {
                Task {
                    do { try await laptop.cancelRun() } catch { toaster.show(error) }
                }
            }
            .buttonStyle(.nexSecondary)
        } else if !included.isEmpty {
            HStack(spacing: Spacing.sm) {
                if running < included.count {
                    Button { run("start") } label: {
                        Label("Start everything", systemImage: "power")
                    }
                    .buttonStyle(.nexPrimary)
                }
                if running > 0 {
                    Button("Stop everything") { confirmStop = true }
                        .buttonStyle(.nexSecondary)
                }
            }
            .disabled(sending)
        }
    }

    private func run(_ action: String) {
        Haptics.tap()
        Task {
            if action == "stop" {
                guard await BiometricGate.allow("Stop everything on your laptop") else { return }
            }
            sending = true
            defer { sending = false }
            do {
                try await laptop.run(action)
            } catch {
                toaster.show(error)
            }
        }
    }
}

enum ServiceIcon {
    static func name(for service: ServiceInfo) -> String {
        switch service.id {
        case "basalt", "llamaserver": "cpu"
        case "hermes-gateway": "point.3.connected.trianglepath.dotted"
        case "hermes-dashboard": "rectangle.3.group"
        case "tailscale": "network"
        case "bridge": "laptopcomputer"
        default: "gearshape.2"
        }
    }

    static func word(for state: String) -> String {
        switch state {
        case "ready": "running"
        case "loading": "loading"
        case "starting": "starting"
        case "crashed": "crashed"
        case "stopping", "restarting", "checking": state
        default: "off"
        }
    }
}

// MARK: - Problems, pinned commands, recent

private struct ProblemsCard: View {
    @EnvironmentObject private var laptop: LaptopStore
    @EnvironmentObject private var router: AppRouter

    var body: some View {
        Button { router.showCheckup = true } label: {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                CardHeader(title: "Needs a look") {
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                ForEach(laptop.problems.prefix(3)) { check in
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                        StateDot(state: check.level)
                        Text(check.title)
                            .font(.subheadline)
                            .multilineTextAlignment(.leading)
                    }
                }
                if laptop.problems.count > 3 {
                    Text("\(laptop.problems.count - 3) more")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .nexCard()
        }
        .buttonStyle(.plain)
    }
}

/// What runs in the terminals right now, one tap away.
private struct TerminalsCard: View {
    @EnvironmentObject private var terminal: TerminalStore
    @EnvironmentObject private var events: EventsStore
    @EnvironmentObject private var router: AppRouter

    var body: some View {
        if !terminal.terminals.isEmpty {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                CardHeader(title: "Terminals")
                ForEach(terminal.terminals.prefix(4)) { info in
                    Button {
                        terminal.selectedID = info.id
                        router.tab = .run
                        router.terminalDraft = ""
                    } label: {
                        HStack(spacing: Spacing.xs) {
                            TerminalStateIcon(info: info, news: terminal.hasNews(info)).frame(width: 16)
                            Text(info.label).font(.subheadline.weight(.medium)).lineLimit(1)
                            Spacer(minLength: Spacing.xs)
                            Text(detail(info)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .frame(minHeight: 32)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .nexCard()
            .onChange(of: events.terminalVersion) { _, _ in Task { await terminal.refresh() } }
        }
    }
    private func detail(_ info: TerminalInfo) -> String {
        if !info.running { return "ended" }
        if let progress = info.progress, progress.state == 1 { return "\(progress.percent) %" }
        if info.busy { return "running for \(TerminalSaved.took(info.commandS ?? 0))" }
        return "ready"
    }
}

private struct PinnedCommandsCard: View {
    @EnvironmentObject private var commands: CommandStore
    @EnvironmentObject private var settings: SettingsStore

    private var pinned: [CommandInfo] {
        settings.pinnedCommands.compactMap { id in
            commands.commands.first { $0.id == id }
        }
    }

    var body: some View {
        if !pinned.isEmpty {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                CardHeader(title: "Pinned commands")
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: Spacing.sm)],
                          spacing: Spacing.sm) {
                    ForEach(pinned) { command in
                        RunCommandButton(command: command) { running in
                            HStack(spacing: 6) {
                                if running { ProgressView().controlSize(.small) }
                                Text(command.name).lineLimit(1)
                            }
                        }
                        .buttonStyle(.nexSecondary)
                    }
                }
            }
            .nexCard()
        }
    }
}

private struct RecentCard: View {
    @EnvironmentObject private var laptop: LaptopStore

    var body: some View {
        if !laptop.timeline.isEmpty {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                CardHeader(title: "Recently") {
                    NavigationLink("All") { TimelineScreen() }
                        .font(.subheadline)
                }
                ForEach(laptop.timeline.prefix(5)) { TimelineRow(event: $0) }
            }
            .nexCard()
        }
    }
}

extension TimelineEvent {
    /// The groups one can look for.
    enum Group: String, CaseIterable, Identifiable {
        case services = "Services", files = "Files", projects = "Projects", power = "Battery", commands = "Commands", windows = "Windows", updates = "Updates", other = "Other"
        var id: String { rawValue }
    }

    var group: Group {
        switch kind {
        case "service", "phone", "watchdog", "bridge", "stack": .services
        case "files", "backup": .files
        case "project": .projects
        case "battery", "power": .power
        case "command", "schedule", "automation", "script": .commands
        case "windows", "memory", "disk", "temperature": .windows
        case "update": .updates
        default: .other
        }
    }
    var icon: String {
        switch group {
        case .services: "gearshape.2.fill"
        case .files: "folder.fill"
        case .projects: "arrow.triangle.branch"
        case .power: "battery.75percent"
        case .commands: "terminal.fill"
        case .windows: "laptopcomputer"
        case .updates: "arrow.down.circle.fill"
        case .other: kind == "security" ? "lock.fill" : "circle.fill"
        }
    }
    var tint: Color {
        level == "bad" || level == "warn" ? Theme.color(for: level) : group.tint
    }
}
extension TimelineEvent.Group {
    var tint: Color {
        switch self {
        case .services: Theme.accent
        case .files: Theme.blue
        case .projects: Theme.teal
        case .power: Theme.success
        case .commands: Theme.violet
        case .windows: Theme.rose
        case .updates: Theme.amber
        case .other: .secondary
        }
    }
}

struct TimelineRow: View {
    let event: TimelineEvent

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
            Image(systemName: event.icon).font(.caption).foregroundStyle(event.tint).frame(width: 20)
            Text(event.text).font(.subheadline)
            Spacer(minLength: Spacing.xs)
            Text(Format.ago(event.t))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Everything the laptop recorded, also while the app was closed.
struct TimelineScreen: View {
    @EnvironmentObject private var laptop: LaptopStore
    @EnvironmentObject private var toaster: Toaster
    @State private var onlyProblems = false
    @State private var only: TimelineEvent.Group?
    @State private var confirmClear = false
    @State private var search = ""

    private var days: [(day: Date, events: [TimelineEvent])] {
        let shown = laptop.timeline.filter { event in
            if onlyProblems, event.level != "warn", event.level != "bad" { return false }
            if let only, event.group != only { return false }
            return search.isEmpty || event.text.localizedCaseInsensitiveContains(search)
        }
        let groups = Dictionary(grouping: shown) {
            Calendar.current.startOfDay(for: Date(timeIntervalSince1970: $0.t))
        }
        return groups.keys.sorted(by: >).map { ($0, groups[$0] ?? []) }
    }

    var body: some View {
        List {
            Section {
                Toggle("Only problems", isOn: $onlyProblems)
                Picker("Show", selection: $only) {
                    Text("Everything").tag(TimelineEvent.Group?.none)
                    ForEach(TimelineEvent.Group.allCases) { Text($0.rawValue).tag(TimelineEvent.Group?.some($0)) }
                }
            }
            .listRowBackground(Theme.surface)
            ForEach(days, id: \.day) { group in
                Section(group.day.formatted(.dateTime.weekday(.wide).day().month())) {
                    ForEach(group.events) { event in
                        HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                            Image(systemName: event.icon).font(.caption).foregroundStyle(event.tint).frame(width: 20)
                                .accessibilityLabel(event.group.rawValue)
                            Text(event.text).font(.subheadline).textSelection(.enabled)
                            Spacer(minLength: Spacing.xs)
                            Text(Date(timeIntervalSince1970: event.t)
                                .formatted(date: .omitted, time: .shortened))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .listRowBackground(Theme.surface)
            }
        }
        .scrollContentBackground(.hidden)
        .nexCanvas()
        .overlay {
            if days.isEmpty {
                EmptyStateView(systemImage: "clock", title: "Nothing here",
                               message: "Starts, stops, alerts and commands show up here.")
            }
        }
        .navigationTitle("Timeline")
        .searchable(text: $search)
        .refreshable { await laptop.refreshTimeline() }
        .toolbar {
            ShareLink(item: days.flatMap(\.events).map { "\(Date(timeIntervalSince1970: $0.t).formatted(date: .numeric, time: .shortened))  \($0.text)" }.joined(separator: "\n"))
                .disabled(days.isEmpty)
            Button("Clear") { confirmClear = true }
                .disabled(laptop.timeline.isEmpty)
        }
        .confirmationDialog("Clear the timeline?", isPresented: $confirmClear,
                            titleVisibility: .visible) {
            Button("Clear", role: .destructive) {
                Task {
                    do { try await laptop.clearTimeline() } catch { toaster.show(error) }
                }
            }
        } message: {
            Text("This removes it from the laptop for all your devices.")
        }
    }
}

// MARK: - Checkup

struct CheckupView: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var laptop: LaptopStore
    @EnvironmentObject private var services: ServiceStore
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.dismiss) private var dismiss
    @State private var fixing: String?

    var body: some View {
        NavigationStack {
            List {
                if let checks = laptop.checks {
                    ForEach(checks) { check in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                                StateDot(state: check.level)
                                Text(check.title).font(.body.weight(.medium))
                            }
                            if !check.detail.isEmpty {
                                Text(check.detail)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            if let fix = check.fix {
                                Button {
                                    apply(fix, for: check)
                                } label: {
                                    if fixing == check.id {
                                        ProgressView()
                                    } else {
                                        Text(label(fix))
                                    }
                                }
                                .buttonStyle(.nexSecondary)
                                .disabled(fixing != nil)
                            }
                        }
                        .padding(.vertical, 4)
                        .listRowBackground(Theme.surface)
                    }
                } else if laptop.checking {
                    ProgressView("Checking your laptop")
                        .frame(maxWidth: .infinity, minHeight: 120)
                        .listRowBackground(Color.clear)
                } else {
                    EmptyStateView(systemImage: "stethoscope", title: "No answer",
                                   message: "The checkup needs a connection to your laptop.")
                        .listRowBackground(Color.clear)
                }
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .navigationTitle("Checkup")
            .navigationBarTitleDisplayMode(.inline)
            .refreshable { await laptop.refreshChecks() }
            .task { await laptop.refreshChecks() }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    ShareLink(item: (laptop.checks ?? []).map { "[\($0.level)] \($0.title)\($0.detail.isEmpty ? "" : ": \($0.detail)")" }.joined(separator: "\n"))
                        .disabled(laptop.checks == nil)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func label(_ fix: CheckFix) -> String {
        switch fix.kind {
        case "stack": return "Start everything"
        case "tailscale": return "Turn on Tailscale"
        case "home": return "Allow"
        default: break
        }
        return fix.action == "restart" ? "Restart it" : "Start it"
    }

    private func apply(_ fix: CheckFix, for check: CheckItem) {
        fixing = check.id
        Task {
            defer { fixing = nil }
            if fix.kind == "stack" {
                do {
                    try await laptop.run("start")
                    dismiss()
                } catch {
                    toaster.show(error)
                }
                return
            }
            if fix.kind == "tailscale" || fix.kind == "home" {
                do {
                    connection.update(try await connection.call { client in
                        try await (fix.kind == "home" ? client.allowAtHome() : client.startTailscale())
                    })
                    if fix.kind == "home" { toaster.show("Now click Yes on the laptop's screen") }
                    await laptop.refreshChecks()
                } catch {
                    toaster.show(error)
                }
                return
            }
            guard let id = fix.id, let action = fix.action else { return }
            if await services.perform(id: id, action: action) {
                await laptop.refreshChecks()
            } else {
                toaster.show(services.failure(of: id), failed: true)
            }
        }
    }
}
