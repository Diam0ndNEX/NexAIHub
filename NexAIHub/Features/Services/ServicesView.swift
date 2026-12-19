import SwiftUI

// MARK: - ServicesView (M19 main screen)

/// One card per service from the laptop's services.json: running state,
/// port, PID, uptime, Start / Stop / Restart (Stop and Restart confirm
/// first, and say what breaking them means), and the last lines of the
/// service's log. Starting a service whose port is held by another one
/// (Basalt vs llama-server) offers to stop the other first.
struct ServicesView: View {
    @EnvironmentObject private var connectionManager: ConnectionManager
    @EnvironmentObject private var serviceStore: ServiceStore
    @EnvironmentObject private var eventsStore: EventsStore
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var confirming: ConfirmAction?
    @State private var showLogFor: String?
    @State private var logService: ServiceInfo?
    /// M21 phase 2: the iPad sidebar selection.
    @State private var iPadSelection: String?

    /// Which service+action a confirmation dialog is open for.
    struct ConfirmAction: Identifiable {
        var id: String { serviceID + action }
        let serviceID: String
        let serviceName: String
        let action: String
        let warning: String?
    }

    var body: some View {
        // M21 phase 2: on iPad the Services tab uses the space — a
        // sidebar with the service list and the selected service's
        // card beside it. iPhone keeps the scrolling card list.
        Group {
            if sizeClass == .regular {
                iPadLayout
            } else {
                phoneLayout
            }
        }
        .onAppear {
            serviceStore.addConsumer()
            Task { await serviceStore.refresh() }
        }
        .onDisappear { serviceStore.removeConsumer() }
        // Stop / Restart confirmations (with the "what breaks" warning).
        .alert(item: $confirming) { item in
            Alert(
                title: Text("\(item.action.capitalizedFirst) \(item.serviceName)?"),
                message: Text(item.warning ?? defaultWarning(item.action)),
                primaryButton: .destructive(Text(item.action.capitalizedFirst)) {
                    Task {
                        await serviceStore.perform(id: item.serviceID,
                                                   action: item.action)
                    }
                },
                secondaryButton: .cancel()
            )
        }
        // Shared-port conflict: explain, offer to stop the other first.
        .alert(item: $serviceStore.conflict) { conflict in
            Alert(
                title: Text("Port \(conflict.port.map { "\($0)" } ?? "?") is taken"),
                message: Text(conflictMessage(conflict)),
                primaryButton: .default(Text("Stop \(conflict.others.first?.name ?? "it") and start")) {
                    Task {
                        await serviceStore.perform(id: conflict.targetID,
                                                   action: "start",
                                                   stopConflicts: true)
                    }
                },
                secondaryButton: .cancel()
            )
        }
        // M21 phase 2: live updates — a pushed service_state event
        // refreshes the cards immediately instead of waiting for the
        // polling cycle.
        .onChange(of: eventsStore.serviceStateVersion) { _ in
            Task { await serviceStore.refresh() }
        }
        // M21 phase 2: the full-screen log viewer per service.
        .sheet(item: $logService) { service in
            LogViewerView(serviceID: service.id, serviceName: service.name)
        }
    }

    private var phoneLayout: some View {
        NavigationStack {
            Group {
                if let error = serviceStore.error, serviceStore.services.isEmpty {
                    EmptyStateView(systemImage: "wifi.exclamationmark",
                                   title: "Can't reach the bridge",
                                   message: error,
                                   actionTitle: "Try again",
                                   action: { Task { await serviceStore.refresh() } })
                } else if serviceStore.services.isEmpty && serviceStore.isLoading {
                    ShimmerRowsView(count: 5)
                        .padding(.top, Spacing.md)
                } else {
                    content
                }
            }
            .navigationTitle("Services")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await serviceStore.refresh() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("Refresh")
                }
            }
        }
    }

    // MARK: iPad layout (M21 phase 2)

    @ViewBuilder
    private var iPadLayout: some View {
        NavigationSplitView {
            List(selection: $iPadSelection) {
                ForEach(serviceStore.services) { service in
                    HStack(spacing: Spacing.sm) {
                        Text(service.name)
                        Spacer(minLength: 0)
                        Circle()
                            .fill(iPadStateColor(service))
                            .frame(width: 8, height: 8)
                    }
                    .tag(service.id)
                }
            }
            .overlay {
                if serviceStore.services.isEmpty && serviceStore.isLoading {
                    ProgressView()
                }
            }
            .navigationTitle("Services")
        } detail: {
            if let selectedID = iPadSelection,
               let selected = serviceStore.services.first(where: { $0.id == selectedID }) {
                ScrollView {
                    ServiceCardView(
                        service: selected,
                        busy: serviceStore.busyID == selected.id,
                        showLog: Binding(
                            get: { showLogFor == selected.id },
                            set: { showLogFor = $0 ? selected.id : nil }),
                        onAction: { action in handleAction(selected, action) },
                        onOpenLog: { logService = selected })
                        .padding()
                }
                .navigationTitle(selected.name)
            } else {
                EmptyStateView(systemImage: "slider.horizontal.3",
                               title: "Pick a service",
                               message: "Select a service on the left to see its card here.",
                               actionTitle: nil, action: nil)
            }
        }
    }

    private func iPadStateColor(_ service: ServiceInfo) -> Color {
        switch service.state ?? (service.running ? "ready" : "stopped") {
        case "loading", "starting":
            return Theme.info
        case "crashed":
            return Theme.danger
        case "ready":
            return Theme.success
        default:
            return Color.secondary
        }
    }

    /// Shared by both layouts: "start" runs at once, stop/restart
    /// confirm first with the service's own warning. M21 phase 3
    /// item 6: stopping a service is a dangerous action — Face ID
    /// first (when the gate is on), then the warning confirmation.
    private func handleAction(_ service: ServiceInfo, _ action: String) {
        if action == "start" {
            Task { await serviceStore.perform(id: service.id, action: action) }
            return
        }
        let present: () -> Void = {
            let warning = action == "stop"
                ? service.stopWarning
                : service.restartWarning
            self.confirming = ConfirmAction(
                serviceID: service.id,
                serviceName: service.name,
                action: action,
                // Empty warnings fall back to the default wording
                // (M21: the bridge card has no restart warning of its
                // own).
                warning: (warning?.isEmpty == false) ? warning : nil)
        }
        if action == "stop" {
            BiometricGate.confirm("Stop \(service.name)?", then: present)
        } else {
            present()
        }
    }

    private var content: some View {
        ScrollView {
            VStack(spacing: Spacing.md) {
                if let configError = serviceStore.configError {
                    GlassCard {
                        Label(configError, systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(Theme.warning)
                    }
                }
                ForEach(serviceStore.services) { service in
                    ServiceCardView(
                        service: service,
                        busy: serviceStore.busyID == service.id,
                        showLog: Binding(
                            get: { showLogFor == service.id },
                            set: { showLogFor = $0 ? service.id : nil }),
                        onAction: { action in handleAction(service, action) },
                        onOpenLog: { logService = service })
                }
            }
            .padding(.horizontal)
            .padding(.bottom, Spacing.lg)
        }
        // M21 phase 2: pull to refresh.
        .refreshable { await serviceStore.refresh() }
    }

    private func conflictMessage(_ conflict: ServiceStore.ServiceConflict) -> String {
        let others = conflict.others.map { "\($0.name)" }.joined(separator: ", ")
        let base = "Only one program can use port \(conflict.port ?? 0) at a time."
        guard !others.isEmpty else {
            return conflict.message ?? "\(base) \(conflict.targetName) can't start until the other one stops."
        }
        return "\(base) Right now \(others) is using it. Stop \(others) and start \(conflict.targetName) instead?"
    }

    private func defaultWarning(_ action: String) -> String {
        switch action {
        case "stop":
            return "Whatever is using this service stops right now."
        case "restart":
            return "The service stops and starts again. Anything using it at this moment is interrupted."
        default:
            return "Start this service?"
        }
    }
}

private extension String {
    var capitalizedFirst: String {
        prefix(1).uppercased() + dropFirst()
    }
}

// MARK: - ServiceCardView

/// M21: cards show the real state (stopped / starting / loading /
/// ready / crashed) with the elapsed time while a service is coming
/// up, the health details of services that answer a health_url
/// (Basalt's model + context), a note from the last action, and only
/// the buttons the bridge says this card allows (status-only cards
/// like Tailscale get none; the bridge card gets "Restart bridge").
private struct ServiceCardView: View {
    let service: ServiceInfo
    let busy: Bool
    @Binding var showLog: Bool
    let onAction: (String) -> Void
    var onOpenLog: (() -> Void)? = nil

    private var stateKey: String {
        service.state ?? (service.running ? "ready" : "stopped")
    }

    private var statePill: (text: String, systemImage: String, tint: Color) {
        let elapsed = service.stateElapsedS
            .map { " \(Self.uptimeString($0))" } ?? ""
        switch stateKey {
        case "loading":
            return ("Loading…\(elapsed)", "hourglass", Theme.info)
        case "starting":
            return ("Starting…\(elapsed)", "hourglass", Theme.info)
        case "crashed":
            return ("Crashed\(elapsed)", "exclamationmark.triangle.fill",
                    Theme.danger)
        case "ready":
            return service.running
                ? ("Ready", "checkmark.circle.fill", Theme.success)
                : ("Ready", "checkmark.circle", Theme.success)
        default:
            return ("Stopped", "stop.circle", Color.secondary)
        }
    }

    /// M21 bug 7: which buttons this card offers. A pre-M21 bridge
    /// (no "actions" key) keeps the old controllable behaviour.
    private func allows(_ name: String) -> Bool {
        if let actions = service.actions {
            return actions.contains(name)
        }
        return service.controllable
    }

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                HStack(alignment: .top, spacing: Spacing.sm) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(service.name)
                            .font(.headline)
                        HStack(spacing: 6) {
                            let pill = statePill
                            PillBadge(text: pill.text,
                                      systemImage: pill.systemImage,
                                      tint: pill.tint)
                            if let port = service.port {
                                PillBadge(text: "port \(port)",
                                          systemImage: "network",
                                          tint: Theme.info)
                            }
                        }
                        HStack(spacing: 10) {
                            if let pid = service.pid {
                                Text("PID \(pid)")
                            }
                            if let uptime = service.uptimeS, service.running {
                                Text("up \(Self.uptimeString(uptime))")
                            }
                            if let startedBy = service.startedBy,
                               startedBy == "bridge" {
                                Text("started by the bridge")
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        // M21: health-answer details (Basalt's model +
                        // context + load progress) when present.
                        if let details = service.details {
                            HStack(spacing: 10) {
                                if let model = details.model {
                                    Text(model)
                                }
                                if let context = details.maxContext {
                                    Text("\(context) ctx")
                                }
                                if let percent = details.percent,
                                   details.loading == true {
                                    Text("loading \(Int(percent))%")
                                }
                            }
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    if busy {
                        ProgressView()
                            .accessibilityLabel("Working")
                    }
                }

                if service.id == "bridge" {
                    // M21 bug 7: the bridge card restarts, never stops.
                    Text("The bridge is this app's connection to the laptop. Restarting it drops this screen for a few seconds; the app reconnects by itself.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else if service.statusOnly == true {
                    Text(service.stopWarning ?? "Status only — this service cannot be started or stopped from the phone.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if let note = service.note, !note.isEmpty {
                    Label(note, systemImage: "info.circle")
                        .font(.caption2)
                        .foregroundStyle(Theme.warning)
                }

                if allows("start") || allows("stop") || allows("restart") {
                    HStack(spacing: Spacing.sm) {
                        if allows("start") {
                            actionButton("Start", systemImage: "play.fill",
                                         disabled: service.running,
                                         action: { onAction("start") })
                        }
                        if allows("stop") {
                            actionButton("Stop", systemImage: "stop.fill",
                                         disabled: !service.running,
                                         action: { onAction("stop") })
                        }
                        if allows("restart") {
                            actionButton(
                                service.id == "bridge"
                                    ? "Restart bridge" : "Restart",
                                systemImage: "arrow.triangle.2.circlepath",
                                disabled: false,
                                action: { onAction("restart") })
                        }
                    }
                }

                if let tail = service.logTail, !tail.isEmpty {
                    HStack {
                        Button {
                            withAnimation(Motion.standardSpring) { showLog.toggle() }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: showLog
                                      ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 10, weight: .bold))
                                Text("Log (\(tail.count) lines)")
                                    .font(.caption)
                            }
                            .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        // M21 phase 2: the full-screen viewer.
                        if service.hasLog == true, let onOpenLog {
                            Button(action: {
                                Haptics.tap()
                                onOpenLog()
                            }) {
                                Label("Full log…",
                                      systemImage: "arrow.up.left.and.arrow.down.right")
                                    .font(.caption)
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                        }
                    }
                    if showLog {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(Array(tail.enumerated()), id: \.offset) { _, line in
                                    Text(line)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .textSelection(.enabled)
                                }
                            }
                        }
                        .frame(maxHeight: 160)
                        .padding(8)
                        .background(.quaternary.opacity(0.4),
                                    in: RoundedRectangle(cornerRadius: 8,
                                                        style: .continuous))
                    }
                }
            }
        }
    }

    private func actionButton(_ title: String, systemImage: String,
                              disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: {
            Haptics.tap()
            action()
        }) {
            Label(title, systemImage: systemImage)
                .font(.footnote.weight(.semibold))
                .frame(maxWidth: .infinity)
                .frame(minHeight: 38)
                .background(.quaternary.opacity(0.5),
                            in: RoundedRectangle(cornerRadius: Radii.chip,
                                                style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled || busy)
        .opacity(disabled || busy ? 0.45 : 1)
    }

    static func uptimeString(_ seconds: Double) -> String {
        let total = Int(seconds)
        if total < 60 { return "\(total)s" }
        if total < 3600 { return "\(total / 60)m \(total % 60)s" }
        return "\(total / 3600)h \((total % 3600) / 60)m"
    }
}