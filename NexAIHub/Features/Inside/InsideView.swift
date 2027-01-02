import Charts
import SwiftUI
import UIKit

enum InsidePage: String, CaseIterable, Identifiable, Hashable {
    case days, battery, display, apps, network, problems, programs, startup, services, about

    /// What belongs together in the list.
    static let groups: [(title: String, pages: [InsidePage])] = [
        ("Right now", [.battery, .display, .apps, .network]),
        ("Over time", [.days, .problems]),
        ("Windows", [.programs, .startup, .services, .about]),
    ]
    var id: String { rawValue }

    var title: String {
        switch self {
        case .days: "Days"
        case .display: "Brightness and power"
        case .apps: "Apps and windows"
        case .battery: "Battery"
        case .problems: "What went wrong"
        case .programs: "Programs"
        case .startup: "Starts by itself"
        case .services: "Windows services"
        case .network: "Network"
        case .about: "About this laptop"
        }
    }
    var detail: String {
        switch self {
        case .days: "Hours on, electricity, heat"
        case .display: "Screen and power mode"
        case .apps: "Start, switch, close"
        case .battery: "Health, cycles, watts"
        case .problems: "Crashes and hardware errors"
        case .programs: "Installed, updates, remove"
        case .startup: "What comes up with Windows"
        case .services: "See, start and stop"
        case .network: "Wi-Fi, speed, devices, ports"
        case .about: "Hardware, Windows, drives"
        }
    }
    var icon: String {
        switch self {
        case .days: "calendar"
        case .display: "sun.max"
        case .apps: "macwindow.on.rectangle"
        case .battery: "battery.75percent"
        case .problems: "exclamationmark.bubble"
        case .programs: "square.stack.3d.up"
        case .startup: "power"
        case .services: "gearshape.2"
        case .network: "network"
        case .about: "laptopcomputer"
        }
    }
}

extension InsidePage {
    var tint: Color {
        switch self {
        case .days: Theme.blue
        case .display: Theme.amber
        case .apps: Theme.violet
        case .battery: Theme.success
        case .problems: Theme.danger
        case .programs: Theme.rose
        case .startup: Theme.accent
        case .services: Theme.violet
        case .network: Theme.blue
        case .about: Theme.teal
        }
    }
}

/// A look inside the laptop.
struct InsideView: View {
    @Environment(\.dismiss) private var dismiss
    @State var path: [InsidePage] = []

    var body: some View {
        NavigationStack(path: $path) {
            List {
                ForEach(InsidePage.groups, id: \.title) { group in
                    Section(group.title) { ForEach(group.pages) { row($0) } }
                        .listRowBackground(Theme.surface)
                }
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .navigationTitle("Inside the laptop")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            .navigationDestination(for: InsidePage.self) { InsidePageView(page: $0, close: { dismiss() }) }
        }
    }
}

private extension InsideView {
    func row(_ page: InsidePage) -> some View {
        NavigationLink(value: page) {
            HStack(spacing: Spacing.sm) {
                IconTile(icon: page.icon, tint: page.tint, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(page.title)
                    Text(page.detail).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct InsidePageView: View {
    let page: InsidePage
    let close: () -> Void

    var body: some View {
        Group {
            switch page {
            case .days: DaysPage()
            case .display: DisplayPage()
            case .apps: AppsPage()
            case .battery: BatteryPage()
            case .problems: ProblemsPage()
            case .programs: ProgramsPage(close: close)
            case .startup: StartupPage()
            case .services: WindowsServicesPage()
            case .network: NetworkPage()
            case .about: AboutPage()
            }
        }
        .navigationTitle(page.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Loads one answer and shows it; the same for every page here.
private struct Asked<Value: Decodable, Content: View>: View {
    let what: String
    var days = 30
    @ViewBuilder let content: (Value, @escaping () async -> Void) -> Content
    @EnvironmentObject private var connection: ConnectionManager
    @State private var value: Value?
    @State private var error: String?

    var body: some View {
        List {
            if let error { Notice(level: "bad", text: error).listRowBackground(Theme.surface) }
            if let value { content(value) { await load(fresh: true) } }
        }
        .scrollContentBackground(.hidden)
        .nexCanvas()
        .overlay {
            if value == nil, error == nil {
                VStack(spacing: Spacing.sm) {
                    ProgressView()
                    Text("Asking Windows").font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .task(id: days) { await load(fresh: false) }
        .refreshable { await load(fresh: true) }
    }

    private func load(fresh: Bool) async {
        do {
            value = try await connection.call { try await $0.inside(Value.self, what, days: days, fresh: fresh) }
            error = nil
        } catch BridgeError.server(let code, _) where code == "not_found" {
            error = "Nex Bridge on the laptop is older than 5.3. Update it in Settings > Updates."
        } catch {
            if !error.isCancelled { self.error = error.localizedDescription }
        }
    }
}

private struct Fact: View {
    let title: String
    let value: String?

    init(_ title: String, _ value: String?) {
        self.title = title
        self.value = value
    }

    var body: some View {
        if let value, !value.isEmpty {
            LabeledContent(title) { Text(value).multilineTextAlignment(.trailing).textSelection(.enabled) }
        }
    }
}

private func day(_ time: Double?) -> String? {
    time.map { Date(timeIntervalSince1970: $0).formatted(date: .abbreviated, time: .omitted) }
}

// MARK: - Battery

private struct BatteryPage: View {
    var body: some View {
        Asked(what: "battery") { (battery: LaptopBattery, _) in
            if battery.there {
                Section { header(battery) }.listRowBackground(Color.clear).listRowInsets(EdgeInsets())
                Section { now(battery) }.listRowBackground(Theme.surface)
                Section { health(battery) } footer: { Text(words(battery)) }.listRowBackground(Theme.surface)
                if battery.history.count > 2 {
                    Section("What a full battery held") { BatteryChart(days: battery.history, design: battery.designWh) }
                        .listRowBackground(Theme.surface)
                }
            } else {
                EmptyStateView(systemImage: "battery.0percent", title: "No battery found",
                               message: "Windows sees no battery. If this is a laptop, its battery may not be connected.")
                    .listRowBackground(Color.clear)
            }
        }
    }

    private func header(_ b: LaptopBattery) -> some View {
        let percent = b.percent ?? 0
        let low = percent <= 20 && b.onAc != true
        var chips: [GaugeHeader.Chip] = []
        if let watts = b.wattsIn { chips.append(.init(title: "Charging", value: String(format: "%.0f W", watts), icon: "bolt.fill")) }
        else if let watts = b.wattsOut {
            chips.append(.init(title: "Uses", value: String(format: "%.0f W", watts), icon: "bolt.slash"))
            if let left = b.leftWh, watts > 1 { chips.append(.init(title: "Lasts", value: Format.duration(left / watts * 3600), icon: "hourglass")) }
        }
        if let health = b.healthPct { chips.append(.init(title: "Health", value: String(format: "%.0f %%", health), icon: "heart.fill")) }
        if let cycles = b.cycles { chips.append(.init(title: "Cycles", value: String(format: "%.0f", cycles), icon: "arrow.triangle.2.circlepath")) }
        return GaugeHeader(share: percent / 100, big: String(format: "%.0f %%", percent),
                           small: b.wattsIn != nil ? "charging" : b.onAc == true ? "plugged in" : "on battery",
                           tint: low ? Theme.danger : Theme.success, chips: chips)
    }

    @ViewBuilder
    private func now(_ b: LaptopBattery) -> some View {
        Fact("Left", b.leftWh.map { String(format: "%.1f Wh", $0) })
        if b.onAc == true, let watts = b.wattsOut {
            Fact("Uses on top of the charger", String(format: "%.1f W", watts))
        } else if b.onAc == true, b.wattsIn == nil {
            Fact("Charger", "Plugged in, not charging")
        }
        Fact("Voltage", b.volt.map { String(format: "%.2f V", $0) })
        if b.onAc == true, b.wattsOut != nil {
            Notice(text: "It is plugged in and still loses charge: the charger gives less than the laptop uses.")
        }
    }

    @ViewBuilder
    private func health(_ b: LaptopBattery) -> some View {
        if let health = b.healthPct {
            VStack(alignment: .leading, spacing: 6) {
                LabeledContent("Health", value: String(format: "%.0f %%", health))
                MeterBar(value: health / 100, tint: health < 60 ? Theme.danger : health < 80 ? Theme.warning : Theme.success)
            }
        }
        Fact("Holds now", b.fullWh.map { String(format: "%.1f Wh", $0) })
        Fact("Held when new", b.designWh.map { String(format: "%.1f Wh", $0) })
        Fact("Charge cycles", b.cycles.map { String(format: "%.0f", $0) })
        Fact("Maker", b.maker)
    }

    private func words(_ b: LaptopBattery) -> String {
        guard let health = b.healthPct else { return "Windows does not say how good the battery still is." }
        if health < 60 { return "It has lost a lot. A new battery makes sense." }
        if health < 80 { return "Noticeably worn. It still works, but lasts shorter." }
        return "In good shape."
    }
}

private struct BatteryChart: View {
    let days: [LaptopBattery.Day]
    let design: Double?

    private var points: [(date: Date, value: Double)] { days.compactMap { day in day.date.map { ($0, day.fullWh) } } }

    var body: some View {
        let values = points.map(\.value)
        let low = (values.min() ?? 0) * 0.95, high = max(values.max() ?? 1, design ?? 0) * 1.02
        Chart {
            ForEach(points, id: \.date) { point in
                LineMark(x: .value("Day", point.date), y: .value("Wh", point.value))
                    .foregroundStyle(Theme.accent)
                    .interpolationMethod(.monotone)
            }
            if let design {
                RuleMark(y: .value("New", design))
                    .foregroundStyle(Color.secondary)
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    .annotation(position: .bottom, alignment: .leading) { Text("New").font(.caption2).foregroundStyle(.secondary) }
            }
        }
        .chartYScale(domain: low...high)
        .frame(height: 180)
        .padding(.vertical, Spacing.xs)
    }
}

// MARK: - What went wrong

private struct ProblemsPage: View {
    @AppStorage("inside.days") private var days = 30
    @EnvironmentObject private var router: AppRouter

    var body: some View {
        Asked(what: "problems", days: days) { (found: LaptopProblems, _) in
            Section {
                Picker("Time", selection: $days) {
                    Text("1 day").tag(1)
                    Text("7 days").tag(7)
                    Text("30 days").tag(30)
                    Text("90 days").tag(90)
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            }
            if found.problems.isEmpty {
                EmptyStateView(systemImage: "checkmark.seal", title: "Nothing went wrong", message: "Windows noted no crash in this time.")
                    .listRowBackground(Color.clear)
            } else {
                Section { ForEach(found.problems) { row($0) } } footer: { Text("From the event log of Windows.") }
                    .listRowBackground(Theme.surface)
            }
        }
    }

    private func row(_ problem: LaptopProblems.Problem) -> some View {
        HStack(alignment: .top, spacing: Spacing.sm) {
            Image(systemName: problem.icon).foregroundStyle(Theme.color(for: problem.level)).frame(width: 26)
            VStack(alignment: .leading, spacing: 3) {
                Text(problem.title)
                if !problem.more.isEmpty { Text(problem.more).font(.footnote).foregroundStyle(.secondary) }
                Text(when(problem)).font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .contextMenu {
            Button("Copy", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = "\(problem.title). \(problem.more) \(when(problem))"
            }
        }
    }

    private func when(_ problem: LaptopProblems.Problem) -> String {
        let last = Date(timeIntervalSince1970: problem.t).formatted(date: .abbreviated, time: .shortened)
        return problem.count == 1 ? last : "\(problem.count) times, last \(last)"
    }
}

// MARK: - Programs

private struct ProgramsPage: View {
    let close: () -> Void
    @EnvironmentObject private var terminal: TerminalStore
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var toaster: Toaster
    @State private var search = ""
    @State private var updates: [LaptopProgramUpdates.Update]?
    @State private var updateError: String?
    @State private var removing: LaptopPrograms.Program?
    @State private var bySize = false

    var body: some View {
        Asked(what: "programs") { (found: LaptopPrograms, _) in
            if search.isEmpty { updateSection }
            Section {
                ForEach(shown(found.programs)) { row($0) }
            } header: { Text("\(found.programs.count) installed") }
                .listRowBackground(Theme.surface)
        }
        .searchable(text: $search, prompt: "Search programs")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(bySize ? "By name" : "By size") { bySize.toggle() }
            }
        }
        .task { await loadUpdates() }
        .confirmationDialog(removing.map { "Remove \($0.name)?" } ?? "", isPresented: $removing.isSet(), titleVisibility: .visible,
                            presenting: removing) { program in
            Button("Remove", role: .destructive) { run(WingetCommand.remove(program.name), name: "Remove \(program.name)") }
        } message: { _ in
            Text("It runs in a terminal, where you can watch it. Some programs ask on the laptop's own screen.")
        }
    }

    @ViewBuilder
    private var updateSection: some View {
        Section {
            if let updateError {
                Text(updateError).font(.footnote).foregroundStyle(.secondary)
            } else if let updates {
                if updates.isEmpty { Label("Everything is up to date", systemImage: "checkmark.circle").foregroundStyle(Theme.success) }
                ForEach(updates) { update in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(update.name)
                            Text("\(update.version) to \(update.available)").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Update") { run(WingetCommand.update(update.id), name: "Update \(update.name)") }.buttonStyle(.borderless)
                    }
                }
                if updates.count > 1 { Button("Update all \(updates.count)") { run(WingetCommand.updateAll, name: "Update all") } }
            } else {
                HStack {
                    ProgressView()
                    Text("Looking for updates").foregroundStyle(.secondary)
                }
            }
        } header: { Text("Updates") } footer: {
            Text("Updates run in a terminal. If Windows asks for permission, it asks on the laptop's own screen, and only there can you allow it.")
        }
        .listRowBackground(Theme.surface)
    }

    private func row(_ program: LaptopPrograms.Program) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(program.name).lineLimit(2)
                Spacer()
                if let bytes = program.bytes { Text(FileLook.size(bytes)).font(.caption).foregroundStyle(.secondary) }
            }
            Text(detail(program)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .swipeActions { Button("Remove") { removing = program }.tint(Theme.danger) }
        .contextMenu {
            Button("Copy the name", systemImage: "doc.on.doc") { UIPasteboard.general.string = program.name }
            Button("Remove", systemImage: "trash", role: .destructive) { removing = program }
        }
    }

    private func detail(_ program: LaptopPrograms.Program) -> String {
        let parts: [String?] = [program.version, program.maker, program.installed]
        return parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    private func shown(_ all: [LaptopPrograms.Program]) -> [LaptopPrograms.Program] {
        let found = search.isEmpty ? all : all.filter { $0.name.localizedStandardContains(search) || ($0.maker ?? "").localizedStandardContains(search) }
        return bySize ? found.sorted { ($0.bytes ?? 0) > ($1.bytes ?? 0) } : found
    }

    private func loadUpdates() async {
        do {
            updates = try await connection.call { try await $0.inside(LaptopProgramUpdates.self, "updates") }.updates
            updateError = nil
        } catch {
            if !error.isCancelled { updateError = error.localizedDescription }
        }
    }

    private func run(_ command: String, name: String) {
        Task {
            guard await terminal.unlock() else { return }
            do {
                // The quoting above is PowerShell's, whatever shell is the favourite.
                let shell = terminal.shells.first { $0.id == "pwsh" || $0.id == "powershell" }?.id
                _ = try await terminal.open(shell: shell, name: String(name.prefix(40)), command: command)
                close()
                router.tab = .run
                router.terminalDraft = ""
            } catch { toaster.show(error) }
        }
    }
}

// MARK: - Starts by itself

private struct StartupPage: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var toaster: Toaster
    @State private var busy: String?
    @State private var asking: StartupItems.Item?

    var body: some View {
        Asked(what: "startup") { (found: StartupItems, again) in
            Section {
                ForEach(found.items) { item in
                    Toggle(isOn: Binding(get: { item.on }, set: { on in
                        if !on, item.isOurs { asking = item } else { change(item, on: on, again) }
                    })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name)
                            Text(item.where.map { "For \($0)" } ?? "").font(.caption).foregroundStyle(.secondary)
                            if let command = item.command { Text(command).font(.caption2).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle) }
                        }
                    }
                    .disabled(busy != nil)
                }
            } footer: { Text("The same switches as in the Task Manager. Fewer programs here mean more free memory after a start. What starts for everybody needs administrator rights to change.") }
                .listRowBackground(Theme.surface)
                .confirmationDialog("Switch off \(asking?.name ?? "")?", isPresented: $asking.isSet(), titleVisibility: .visible, presenting: asking) { item in
                    Button("Switch off", role: .destructive) { change(item, on: false, again) }
                } message: { _ in Text("Then your phone can't reach the laptop after its next start, until you start it there.") }
        }
    }

    private func change(_ item: StartupItems.Item, on: Bool, _ again: @escaping () async -> Void) {
        busy = item.id
        Task {
            defer { busy = nil }
            do {
                let said = try await connection.call { try await $0.startupSwitch(StartupSwitch(place: item.place, name: item.name, on: on)) }
                toaster.show(said.ok ? (on ? "Starts with Windows" : "Stays off") : said.message ?? "It did not work", failed: !said.ok)
            } catch { toaster.show(error) }
            await again()
        }
    }
}

// MARK: - Windows services

private struct WindowsServicesPage: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var toaster: Toaster
    @State private var search = ""
    @State private var onlyRunning = true
    @State private var busy: String?
    @State private var stopping: WindowsServices.Service?

    var body: some View {
        Asked(what: "services") { (found: WindowsServices, again) in
            Section {
                ForEach(shown(found.services)) { service in row(service, again) }
            } footer: { Text("Most of them belong to Windows. Starting and stopping usually needs administrator rights.") }
                .listRowBackground(Theme.surface)
                .confirmationDialog("Stop \(stopping?.name ?? stopping?.id ?? "")?", isPresented: $stopping.isSet(), titleVisibility: .visible, presenting: stopping) { service in
                    Button("Stop", role: .destructive) { act(service, "stop", again) }
                } message: { _ in Text("Windows or other programs may need it. After a restart of the laptop it is as before.") }
        }
        .searchable(text: $search, prompt: "Search services")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { Button(onlyRunning ? "Show all" : "Only running") { onlyRunning.toggle() } }
        }
    }

    private func shown(_ all: [WindowsServices.Service]) -> [WindowsServices.Service] {
        all.filter { service in
            guard search.isEmpty else {
                return (service.name ?? "").localizedStandardContains(search) || service.id.localizedStandardContains(search)
            }
            return !onlyRunning || service.running
        }
    }

    private func row(_ service: WindowsServices.Service, _ again: @escaping () async -> Void) -> some View {
        HStack(alignment: .top, spacing: Spacing.sm) {
            StateDot(state: service.running ? "ready" : "stopped").padding(.top, 6)
            VStack(alignment: .leading, spacing: 2) {
                Text(service.name ?? service.id)
                if let about = service.about, !about.isEmpty { Text(about).font(.caption).foregroundStyle(.secondary).lineLimit(3) }
                Text("\(service.id), starts \(start(service.start))").font(.caption2).foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
            if busy == service.id {
                ProgressView().frame(width: 44, height: 44)
            } else {
                Menu {
                    if service.running {
                        Button("Restart", systemImage: "arrow.clockwise") { act(service, "restart", again) }
                        Button("Stop", systemImage: "stop", role: .destructive) { stopping = service }
                    } else {
                        Button("Start", systemImage: "play") { act(service, "start", again) }
                    }
                    Button("Copy the name", systemImage: "doc.on.doc") { UIPasteboard.general.string = service.id }
                } label: { Image(systemName: "ellipsis").frame(width: 44, height: 44) }
                    .accessibilityLabel("Options for \(service.name ?? service.id)")
            }
        }
    }

    private func start(_ mode: String?) -> String {
        switch mode {
        case "Auto": "with Windows"
        case "Manual": "when needed"
        case "Disabled": "never"
        default: mode ?? "?"
        }
    }

    private func act(_ service: WindowsServices.Service, _ action: String, _ again: @escaping () async -> Void) {
        Task {
            guard await BiometricGate.allow("\(action.capitalized) \(service.name ?? service.id)") else { return }
            busy = service.id
            defer { busy = nil }
            do {
                let said = try await connection.call { try await $0.windowsService(WindowsServiceAction(id: service.id, action: action)) }
                toaster.show(said.message ?? "Done", failed: !said.ok)
            } catch { toaster.show(error) }
            await again()
        }
    }
}

// MARK: - Network

private struct NetworkPage: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var toaster: Toaster
    @State private var speed: NetworkSpeed?
    @State private var measuring = false
    @State private var asking = false

    var body: some View {
        Asked(what: "network") { (found: LaptopNetwork, _) in
            Section { header(found) }.listRowBackground(Color.clear).listRowInsets(EdgeInsets())
            Section {
                Button { asking = true } label: {
                    HStack {
                        Label(measuring ? "Measuring" : speed == nil ? "Speed test" : "Measure again", systemImage: "gauge.with.dots.needle.67percent")
                        Spacer()
                        if measuring { ProgressView() }
                    }
                }
                .disabled(measuring)
            }
            .listRowBackground(Theme.surface)
            if !found.devices.isEmpty {
                Section("Your devices on Tailscale") { ForEach(found.devices) { device($0) } }.listRowBackground(Theme.surface)
            }
            ForEach(found.adapters, id: \.self) { adapter in
                Section(adapter.name ?? "Connection") {
                    Fact("Device", adapter.device)
                    Fact("Network", adapter.network)
                    Fact("Address", adapter.ip.joined(separator: "\n"))
                    Fact("Link", adapter.bps.flatMap { $0 > 0 ? Self.mbit(Double($0) / 8) : nil })
                }
                .listRowBackground(Theme.surface)
            }
            Section {
                Fact("Router", found.gateway)
                Fact("DNS", found.dns.joined(separator: "\n"))
                NavigationLink("Ports in use") { PortsPage().navigationTitle("Ports in use").navigationBarTitleDisplayMode(.inline) }
            }
            .listRowBackground(Theme.surface)
        }
        .confirmationDialog("Measure the laptop's internet?", isPresented: $asking, titleVisibility: .visible) {
            Button("Start") { measure() }
        } message: { Text("It takes about 15 seconds and can use up to 300 MB. Think twice on a mobile hotspot.") }
    }

    private func header(_ found: LaptopNetwork) -> some View {
        var chips: [GaugeHeader.Chip] = []
        if let speed {
            chips.append(.init(title: "Download", value: Self.mbit(speed.downBps), icon: "arrow.down"))
            chips.append(.init(title: "Upload", value: Self.mbit(speed.upBps), icon: "arrow.up"))
        }
        if let ping = found.pingMs { chips.append(.init(title: "Answers in", value: String(format: "%.0f ms", ping), icon: "timer")) }
        if let band = found.wifi?.band { chips.append(.init(title: "Band", value: band, icon: "wave.3.right")) }
        let online = found.pingMs != nil
        guard let wifi = found.wifi, let signal = wifi.signalPct else {
            return GaugeHeader(share: online ? 1 : 0, big: online ? "Online" : "Offline", small: found.wifi?.name ?? "by cable",
                               tint: online ? Theme.success : Theme.danger, chips: chips)
        }
        return GaugeHeader(share: Double(signal) / 100, big: "\(signal) %", small: wifi.name,
                           tint: !online ? Theme.danger : signal < 40 ? Theme.warning : Theme.blue, chips: chips)
    }

    static func mbit(_ bytes: Double) -> String { "\(Int((bytes * 8 / 1_000_000).rounded()).formatted()) Mbit/s" }

    private func device(_ device: LaptopNetwork.Device) -> some View {
        HStack(spacing: Spacing.sm) {
            StateDot(state: device.online ? "ready" : "stopped")
            VStack(alignment: .leading, spacing: 2) {
                Text(device.own ? "\(device.name) (this laptop)" : device.name)
                Text([device.system, device.ip].compactMap { $0 }.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(device.online ? (device.direct ? "direct" : "online") : device.seen.map { Format.ago($0) } ?? "offline")
                .font(.caption).foregroundStyle(.secondary)
        }
        .contextMenu {
            if let ip = device.ip { Button("Copy the address", systemImage: "doc.on.doc") { UIPasteboard.general.string = ip } }
        }
    }

    private func measure() {
        measuring = true
        Task {
            do { speed = try await connection.call { try await $0.networkSpeed() } } catch { toaster.show(error) }
            measuring = false
        }
    }
}

private struct PortsPage: View {
    var body: some View {
        Asked(what: "ports") { (found: LaptopPorts, _) in
            Section {
                ForEach(found.ports) { port in
                    HStack {
                        Text(String(port.port)).font(NexFont.mono).frame(width: 62, alignment: .leading)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(port.name ?? "Process \(port.pid)")
                            if let what = port.what { Text(what).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                }
            } footer: { Text("Programs that wait for connections. To end one, see Monitor > Processes.") }
                .listRowBackground(Theme.surface)
        }
    }
}

// MARK: - About

private struct AboutPage: View {
    var body: some View {
        Asked(what: "about") { (laptop: LaptopAbout, _) in
            Section { header(laptop) }.listRowBackground(Color.clear).listRowInsets(EdgeInsets())
            Section("Laptop") {
                Fact("Type", laptop.family == nil ? nil : laptop.model)
                Fact("Maker", laptop.maker)
                Fact("Processor", laptop.cpu?.trimmingCharacters(in: .whitespaces))
                Fact("Cores", laptop.cores.map { "\($0), \(laptop.threads ?? $0) threads" })
                Fact("BIOS", [laptop.bios, day(laptop.biosDate)].compactMap { $0 }.joined(separator: ", "))
            }
            .listRowBackground(Theme.surface)
            Section("Graphics") {
                ForEach(laptop.gpus, id: \.self) { gpu in
                    Fact(gpu.name ?? "Graphics", [gpu.driver.map { "Driver \($0)" }, day(gpu.date)].compactMap { $0 }.joined(separator: ", "))
                }
            }
            .listRowBackground(Theme.surface)
            Section("Memory") {
                ForEach(Array(laptop.memory.enumerated()), id: \.offset) { _, stick in
                    Fact(stick.slot ?? "Module", memory(stick))
                }
            }
            .listRowBackground(Theme.surface)
            Section("Drives") {
                ForEach(laptop.disks, id: \.self) { disk in drive(disk) }
            }
            .listRowBackground(Theme.surface)
            Section("Windows") {
                Fact("Version", [laptop.windows?.replacingOccurrences(of: "Microsoft ", with: ""), laptop.release].compactMap { $0 }.joined(separator: " "))
                Fact("Build", laptop.build)
                Fact("Installed", day(laptop.installed))
                Fact("Started", laptop.boot.map { Format.ago($0) })
            }
            .listRowBackground(Theme.surface)
        }
    }

    private func header(_ laptop: LaptopAbout) -> some View {
        let memory = laptop.memory.compactMap(\.bytes).reduce(0, +)
        return VStack(spacing: Spacing.sm) {
            IconTile(icon: "laptopcomputer", tint: Theme.teal, size: 76)
            Text(laptop.family ?? laptop.model ?? "Laptop").font(NexFont.hero).multilineTextAlignment(.center).minimumScaleFactor(0.6).lineLimit(2)
            HStack(spacing: Spacing.xs) {
                if memory > 0 { HeaderChip(chip: .init(title: "Memory", value: "\(memory >> 30) GB", icon: "memorychip")) }
                if let cores = laptop.cores { HeaderChip(chip: .init(title: "Cores", value: "\(cores)", icon: "cpu")) }
                if !laptop.disks.isEmpty {
                    let good = laptop.disks.allSatisfy { $0.health == "Healthy" }
                    HeaderChip(chip: .init(title: "Drives", value: good ? "Healthy" : "Look below", icon: good ? "checkmark.seal.fill" : "exclamationmark.triangle.fill"))
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Spacing.xs)
    }

    private func memory(_ stick: LaptopAbout.Memory) -> String {
        var parts: [String] = []
        if let bytes = stick.bytes { parts.append("\(bytes >> 30) GB") }
        if let speed = stick.mhz, speed > 0 { parts.append("\(speed) MT/s") }
        if let maker = stick.maker { parts.append(maker) }
        return parts.joined(separator: ", ")
    }

    private func drive(_ disk: LaptopAbout.Disk) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(disk.name ?? "Drive")
                Text([FileLook.size(disk.bytes), disk.kind ?? "", disk.bus ?? ""].filter { !$0.isEmpty }.joined(separator: ", "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(disk.health ?? "").foregroundStyle(disk.health == "Healthy" ? Theme.success : Theme.warning)
        }
    }
}
