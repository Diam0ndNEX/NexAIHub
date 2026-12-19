import SwiftUI

// MARK: - OverviewView (M21 phase 3 item 1)

/// The new first tab: one glance at everything — model ready or not
/// with the latest speed, Hermes gateway up/down, RAM available, GPU
/// temperature, battery/charger and the recent alerts — with the most
/// used actions as buttons (restart Basalt, restart gateway, speed
/// test, processes).
struct OverviewView: View {
    @EnvironmentObject private var connectionManager: ConnectionManager
    @EnvironmentObject private var serviceStore: ServiceStore
    @EnvironmentObject private var systemMonitor: SystemMonitor
    @EnvironmentObject private var eventsStore: EventsStore
    @EnvironmentObject private var speedTestStore: SpeedTestStore

    @State private var showSpeedTest = false
    @State private var showProcesses = false
    @State private var busyAction: String?
    @State private var actionMessage: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: Spacing.md) {
                    if case .offline(let message) = connectionManager.linkState {
                        GlassCard {
                            Label(message, systemImage: "wifi.exclamationmark")
                                .font(.footnote)
                                .foregroundStyle(Theme.warning)
                        }
                    }
                    statusGrid
                    actionsCard
                    alertsCard
                }
                .padding(.horizontal)
                .padding(.bottom, Spacing.lg)
            }
            .background(AppBackground())
            .navigationTitle("Overview")
            .refreshable {
                await serviceStore.refresh()
                await systemMonitor.refresh()
                await speedTestStore.refresh()
            }
            .onAppear {
                serviceStore.addConsumer()
                systemMonitor.addConsumer()
                speedTestStore.addConsumer()
            }
            .onDisappear {
                serviceStore.removeConsumer()
                systemMonitor.removeConsumer()
                speedTestStore.removeConsumer()
            }
            .sheet(isPresented: $showSpeedTest) {
                SpeedTestView()
            }
            .sheet(isPresented: $showProcesses) {
                ProcessesView()
            }
            .overlay(alignment: .bottom) {
                if let actionMessage {
                    Text(actionMessage)
                        .font(.footnote)
                        .padding(10)
                        .background(.regularMaterial,
                                    in: RoundedRectangle(cornerRadius: 10,
                                                         style: .continuous))
                        .padding(.bottom, Spacing.md)
                        .onAppear {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                                withAnimation { self.actionMessage = nil }
                            }
                        }
                }
            }
        }
    }

    // MARK: Status grid

    private var basaltCard: ServiceInfo? {
        serviceStore.services.first { $0.id == "basalt" }
    }

    private var gatewayCard: ServiceInfo? {
        serviceStore.services.first { $0.id == "hermes-gateway" }
    }

    private var statusGrid: some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())],
                  spacing: Spacing.md) {
            tile(title: "Model",
                 value: modelValue,
                 detail: modelDetail,
                 systemImage: "cpu",
                 tint: modelTint)
            tile(title: "Speed",
                 value: speedValue,
                 detail: speedDetail,
                 systemImage: "speedometer",
                 tint: Theme.accent)
            tile(title: "Gateway",
                 value: gatewayCard?.running == true ? "up" : "down",
                 detail: gatewayCard?.running == true
                     ? "Hermes gateway is running"
                     : "hermes gateway start from here or on the laptop",
                 systemImage: "network",
                 tint: gatewayCard?.running == true ? Theme.success
                                                    : Theme.warning)
            tile(title: "RAM available",
                 value: ramValue,
                 detail: ramDetail,
                 systemImage: "memorychip",
                 tint: ramTint)
            tile(title: "GPU",
                 value: gpuValue,
                 detail: gpuDetail,
                 systemImage: "display",
                 tint: Theme.accent)
            tile(title: "Battery",
                 value: batteryValue,
                 detail: batteryDetail,
                 systemImage: batteryIcon,
                 tint: batteryTint)
        }
    }

    private func tile(title: String, value: String, detail: String,
                      systemImage: String, tint: Color) -> some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 6) {
                Label(title, systemImage: systemImage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(tint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var modelValue: String {
        guard let card = basaltCard else { return "unknown" }
        switch card.state {
        case "ready": return "ready"
        case "loading": return "loading…"
        case "starting": return "starting…"
        case "crashed": return "crashed"
        default: return card.running ? "running" : "stopped"
        }
    }

    private var modelDetail: String {
        if let details = basaltCard?.details {
            var parts: [String] = []
            if let model = details.model { parts.append(model) }
            if let percent = details.percent {
                parts.append(String(format: "%.0f%% loaded", percent))
            }
            if !parts.isEmpty { return parts.joined(separator: " · ") }
        }
        if let elapsed = basaltCard?.stateElapsedS,
           basaltCard?.state == "loading" {
            return "loading for \(Int(elapsed))s"
        }
        return "Basalt on your laptop"
    }

    private var modelTint: Color {
        switch basaltCard?.state {
        case "ready": return Theme.success
        case "loading", "starting": return Theme.accent
        case "crashed": return Theme.danger
        default: return Theme.warning
        }
    }

    private var speedValue: String {
        if let entry = speedTestStore.state?.latest,
           let tps = entry.genTps {
            return String(format: "%.0f tok/s", tps)
        }
        return "—"
    }

    private var speedDetail: String {
        if speedTestStore.isRunning { return "speed test running…" }
        if let entry = speedTestStore.state?.latest, let t = entry.t {
            return "last test \(Self.relative(t))"
        }
        return "no speed test yet — run one"
    }

    private var ramValue: String {
        guard let sample = systemMonitor.latest,
              let available = sample.ramAvailableMb else { return "—" }
        return String(format: "%.1f GB", available / 1024.0)
    }

    private var ramDetail: String {
        guard let sample = systemMonitor.latest else { return "—" }
        if let used = sample.ramUsedMb, let total = sample.ramTotalMb,
           total > 0 {
            return String(format: "%.0f%% of %.0f GB in use",
                          used / total * 100.0, total / 1024.0)
        }
        return "of the laptop's memory"
    }

    private var ramTint: Color {
        guard let available = systemMonitor.latest?.ramAvailableMb else {
            return Theme.accent
        }
        return available < 1024 ? Theme.danger
                                : (available < 2048 ? Theme.warning
                                                    : Theme.success)
    }

    private var gpuValue: String {
        guard let temp = systemMonitor.latest?.gpu?.tempC else { return "—" }
        return String(format: "%.0f°C", temp)
    }

    private var gpuDetail: String {
        guard let gpu = systemMonitor.latest?.gpu else {
            return "no GPU reading"
        }
        if let name = gpu.name { return name }
        if let util = gpu.utilPct {
            return String(format: "%.0f%% util", util)
        }
        return "—"
    }

    private var batteryValue: String {
        guard let battery = systemMonitor.latest?.battery,
              let percent = battery.percent else { return "—" }
        return String(format: "%.0f%%", percent)
    }

    private var batteryDetail: String {
        guard let battery = systemMonitor.latest?.battery else {
            return "—"
        }
        if battery.onAc == true {
            return battery.charging == true ? "charging" : "plugged in"
        }
        return "on battery"
    }

    private var batteryIcon: String {
        guard let battery = systemMonitor.latest?.battery else {
            return "batteryquestion"
        }
        if battery.onAc == true { return "battery.100percent.bolt" }
        if let percent = battery.percent {
            if percent <= 20 { return "battery.25" }
            return "battery.75"
        }
        return "batteryquestion"
    }

    private var batteryTint: Color {
        guard let battery = systemMonitor.latest?.battery else {
            return Theme.accent
        }
        if battery.onAc == true { return Theme.success }
        if let percent = battery.percent, percent <= 20 {
            return Theme.warning
        }
        return Theme.accent
    }

    // MARK: Actions

    private var actionsCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                Text("Quick actions")
                    .font(.subheadline.weight(.semibold))
                LazyVGrid(columns: [GridItem(.flexible()),
                                    GridItem(.flexible())],
                          spacing: Spacing.sm) {
                    actionButton("Restart Basalt", "arrow.clockwise",
                                 busy: busyAction == "basalt") {
                        runAction(id: "basalt", action: "restart")
                    }
                    actionButton("Restart gateway", "arrow.clockwise",
                                 busy: busyAction == "hermes-gateway") {
                        runAction(id: "hermes-gateway", action: "restart")
                    }
                    actionButton("Speed test", "speedometer",
                                 busy: speedTestStore.isRunning) {
                        showSpeedTest = true
                    }
                    actionButton("Processes", "list.bullet", busy: false) {
                        showProcesses = true
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func actionButton(_ title: String, _ icon: String,
                              busy: Bool,
                              action: @escaping () -> Void) -> some View {
        Button {
            Haptics.tap()
            action()
        } label: {
            HStack(spacing: 6) {
                if busy {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: icon)
                }
                Text(title)
                    .font(.footnote.weight(.medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(Theme.accentGradient,
                        in: RoundedRectangle(cornerRadius: Radii.button,
                                             style: .continuous))
            .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
        .disabled(busy)
    }

    private func runAction(id: String, action: String) {
        busyAction = id
        Task {
            let ok = await serviceStore.perform(id: id, action: action)
            busyAction = nil
            let name = serviceStore.services
                .first { $0.id == id }?.name ?? id
            actionMessage = ok
                ? "\(name): \(action) requested"
                : (serviceStore.error ?? "\(name): the \(action) failed")
        }
    }

    // MARK: Alerts

    private var alertsCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                HStack {
                    Label("Recent alerts", systemImage: "bell")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    if !eventsStore.streamUp {
                        Text("stream offline")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                if eventsStore.recentEvents.isEmpty {
                    Text("Nothing has happened on the laptop yet — service changes, battery crossings, watchdog restarts and scheduled results show up here.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(eventsStore.recentEvents.prefix(5)) { event in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "circle.fill")
                                .font(.system(size: 5))
                                .foregroundStyle(.secondary)
                                .padding(.top, 6)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(event.text)
                                    .font(.caption)
                                Text(Self.relative(event.date.timeIntervalSince1970))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    static func relative(_ epoch: Double) -> String {
        let seconds = Date().timeIntervalSince1970 - epoch
        if seconds < 60 { return "just now" }
        if seconds < 3600 { return "\(Int(seconds / 60)) min ago" }
        if seconds < 86400 { return "\(Int(seconds / 3600)) h ago" }
        return "\(Int(seconds / 86400)) d ago"
    }
}