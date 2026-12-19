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
    @State private var confirming: ConfirmAction?
    @State private var showLogFor: String?

    /// Which service+action a confirmation dialog is open for.
    struct ConfirmAction: Identifiable {
        var id: String { serviceID + action }
        let serviceID: String
        let serviceName: String
        let action: String
        let warning: String?
    }

    var body: some View {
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
                        onAction: { action in
                            if action == "start" {
                                Task { await serviceStore.perform(id: service.id,
                                                                  action: action) }
                            } else {
                                confirming = ConfirmAction(
                                    serviceID: service.id,
                                    serviceName: service.name,
                                    action: action,
                                    warning: action == "stop"
                                        ? service.stopWarning : service.restartWarning)
                            }
                        })
                }
            }
            .padding(.horizontal)
            .padding(.bottom, Spacing.lg)
        }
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

private struct ServiceCardView: View {
    let service: ServiceInfo
    let busy: Bool
    @Binding var showLog: Bool
    let onAction: (String) -> Void

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                HStack(alignment: .top, spacing: Spacing.sm) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(service.name)
                            .font(.headline)
                        HStack(spacing: 6) {
                            PillBadge(
                                text: service.running ? "Running" : "Stopped",
                                systemImage: service.running
                                    ? "checkmark.circle.fill" : "stop.circle",
                                tint: service.running ? Theme.success : Color.secondary)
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
                    }
                    Spacer(minLength: 0)
                    if busy {
                        ProgressView()
                            .accessibilityLabel("Working")
                    }
                }

                if service.id == "bridge" {
                    // The bridge cannot start or stop itself from here.
                    Text("The bridge is this app's connection to the laptop. Stopping it drops this screen until it is back.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                HStack(spacing: Spacing.sm) {
                    actionButton("Start", systemImage: "play.fill",
                                 disabled: service.running || !service.controllable,
                                 action: { onAction("start") })
                    actionButton("Stop", systemImage: "stop.fill",
                                 disabled: !service.running || !service.controllable,
                                 action: { onAction("stop") })
                    actionButton("Restart", systemImage: "arrow.triangle.2.circlepath",
                                 disabled: !service.controllable,
                                 action: { onAction("restart") })
                }

                if let tail = service.logTail, !tail.isEmpty {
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