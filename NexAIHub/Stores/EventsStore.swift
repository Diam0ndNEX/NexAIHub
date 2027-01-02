import Foundation
import Combine

// MARK: - EventsStore (M20)

/// Keeps the GET /v1/events stream open while the app is connected
/// (BRIDGE_API.md section 15). The bridge pushes:
///   - service_state  when a watched service starts/stops,
///   - battery        on threshold crossings (plugged/unplugged/low),
///   - schedule_run   when a scheduled command finished,
///   - snapshot       once per stream (current state, for priming).
///
/// Each event type can be muted in Settings > Alerts. The most recent
/// events stay in `recentEvents` so Settings can show what happened.
///
/// The stream restarts automatically: the link-state sink below reacts
/// to every probe, and a stream that dies while the link stays up is
/// retried after a short backoff.
@MainActor
final class EventsStore: ObservableObject {
    /// One line of laptop event history (newest first).
    struct EventRecord: Identifiable, Hashable {
        var id = UUID()
        var date = Date()
        var text: String
    }

    @Published private(set) var recentEvents: [EventRecord] = []
    /// True while the /v1/events stream is actually open.
    @Published private(set) var streamUp = false
    /// M21 phase 2: bumps on every service_state event so the
    /// Services screen can refresh immediately (live updates) instead
    /// of waiting for its polling cycle.
    @Published private(set) var serviceStateVersion = 0
    /// Bumps on every event, so Home can reload the timeline.
    @Published private(set) var eventVersion = 0
    /// The laptop sent a file.
    @Published private(set) var sentVersion = 0
    /// Bumps when a terminal was opened, closed or got something done.
    @Published private(set) var terminalVersion = 0

    private let connectionManager: ConnectionManager
    private let settings: SettingsStore
    private var streamTask: Task<Void, Never>?
    private var linkCancellable: AnyCancellable?

    init(connectionManager: ConnectionManager, settings: SettingsStore) {
        self.connectionManager = connectionManager
        self.settings = settings

        // (Re)connect the stream on every link-state change: probes,
        // reconnects, manual disconnects. removeDuplicates() keeps the
        // sink from firing when the state does not actually change.
        // Only when the way to the laptop changed: each look at the network
        // measures a new latency, and the stream was cut off every time.
        linkCancellable = connectionManager.$linkState
            .map { state -> Endpoint? in if case .connected(let endpoint, _) = state { endpoint } else { nil } }
            .removeDuplicates()
            .sink { [weak self] endpoint in
                guard let self else { return }
                Task { @MainActor in
                    if endpoint != nil {
                        self.startStream()
                    } else {
                        self.stopStream()
                    }
                }
            }
    }

    deinit {
        linkCancellable?.cancel()
    }

    // MARK: Stream lifecycle

    private func startStream() {
        stopStream()
        guard connectionManager.client != nil else { return }
        streamTask = Task { [weak self] in
            guard let self else { return }
            // Retry loop: a stream that dies while the link stays up
            // (bridge restart, Wi-Fi hiccup) is reopened after a pause.
            // A link change cancels this task and starts a fresh one.
            while !Task.isCancelled {
                guard let client = self.connectionManager.client else { return }
                do {
                    for try await event in client.events() {
                        if Task.isCancelled { break }
                        self.handle(event)
                    }
                } catch {
                    // Stream ended (cancelled, dropped, 401, ...).
                    // Fall through to the backoff below; the link sink
                    // or the next iteration takes over from there.
                }
                if Task.isCancelled { break }
                // Soon when it worked until now (the app was in the background).
                let soon = self.streamUp
                self.streamUp = false
                try? await Task.sleep(nanoseconds: soon ? 1_000_000_000 : 10_000_000_000)
            }
        }
    }

    func stopStream() {
        streamTask?.cancel()
        streamTask = nil
        streamUp = false
    }

    // MARK: Event handling

    private func handle(_ event: BridgeEvent) {
        switch event {
        case .snapshot(let snapshot):
            streamUp = true
            record("Watching \(snapshot.services.count) laptop services")
        case .serviceState(let state):
            streamUp = true
            serviceStateVersion += 1
            let verb = state.running ? "started" : "stopped"
            record("\(state.name) \(verb)")
            if settings.alertsServiceState {
                NotificationService.requestAuthorizationIfNeeded()
                // M21: a service that opens its port before the model
                // is loaded reports "loading" — say that honestly.
                let detail: String
                if state.running && state.state == "loading" {
                    detail = "\(state.name) is starting — its model is still loading."
                } else {
                    detail = "\(state.name) is now \(state.running ? "running" : "stopped") on your laptop."
                }
                NotificationService.notify(
                    title: state.running ? "Service started" : "Service stopped",
                    body: detail)
            }
        case .battery(let battery):
            streamUp = true
            let percent = battery.percent.map { String(format: "%.0f%%", $0) } ?? "?"
            let title: String
            let body: String
            switch battery.why {
            case "plugged_in":
                title = "Plugged in"
                body = "Laptop is plugged in (\(percent))."
            case "on_battery":
                title = "On battery"
                body = "Laptop unplugged — running on battery (\(percent))."
            case "low_battery":
                title = "Low battery"
                body = "Laptop battery at \(percent) — plug it in before it dies."
            case "charging_resumed":
                title = "Charging resumed"
                body = "Charging resumed (\(percent))."
            default:
                title = "Battery"
                body = "Battery is now \(percent)."
            }
            record(body)
            if settings.alertsBattery {
                NotificationService.requestAuthorizationIfNeeded()
                NotificationService.notify(title: title, body: body)
            }
        case .scheduleRun(let run):
            streamUp = true
            let name = run.commandName ?? run.commandId
            let body = run.ok
                ? "Scheduled run finished: \(name)"
                : "Scheduled run failed: \(name) (exit \(run.exitCode.map(String.init) ?? "?"))"
            record(body)
            if settings.alertsSchedules {
                NotificationService.requestAuthorizationIfNeeded()
                NotificationService.notify(
                    title: run.ok ? "Scheduled command finished"
                                  : "Scheduled command failed",
                    body: body)
            }
        case .watchdog(let event):
            // M21 phase 3: the watchdog restarted a service.
            streamUp = true
            record("Watchdog: \(event.message)")
            if settings.alertsWatchdog {
                NotificationService.requestAuthorizationIfNeeded()
                NotificationService.notify(title: "Watchdog restart",
                                           body: event.message)
            }
        case .automation(let event):
            streamUp = true
            record(event.message)
            if settings.alertsWatchdog {
                NotificationService.requestAuthorizationIfNeeded()
                NotificationService.notify(title: event.ok ? "Automation" : "Automation failed", body: event.message)
            }
        case .terminals:
            streamUp = true
            terminalVersion += 1
        case .terminalDone(let event):
            streamUp = true
            terminalVersion += 1
            // Somebody who looks at it sees it anyway.
            guard event.watching == 0 else { return }
            let took = TerminalSaved.took(event.seconds)
            let body = event.exitCode == 0 ? "Done after \(took): \(event.command)" : "Failed after \(took) (exit \(event.exitCode)): \(event.command)"
            record("\(event.name): \(body)")
            if settings.alertsTerminal {
                NotificationService.requestAuthorizationIfNeeded()
                NotificationService.notify(title: "Terminal \(event.name)", body: body, terminal: event.id)
            }
        case .sent(let event):
            streamUp = true
            sentVersion += 1
            record("From your laptop: \(event.name)")
            NotificationService.requestAuthorizationIfNeeded()
            NotificationService.notify(title: "From your laptop", body: event.name)
        case .alert(let event):
            streamUp = true
            record(event.message)
            if settings.alertsWatchdog {
                NotificationService.requestAuthorizationIfNeeded()
                NotificationService.notify(title: "Laptop alert", body: event.message)
            }
        case .ramLow(let event):
            // M21 phase 3: available RAM dropped under the limit.
            streamUp = true
            let gb = String(format: "%.1f", event.ramAvailableMb / 1024.0)
            let limit = event.thresholdMb.map(String.init) ?? "?"
            let body = "Available RAM is \(gb) GB — under the \(limit) MB limit."
            record(body)
            if settings.alertsWatchdog {
                NotificationService.requestAuthorizationIfNeeded()
                NotificationService.notify(title: "RAM is low", body: body)
            }
        }
    }

    private func record(_ text: String) {
        eventVersion += 1
        recentEvents.insert(EventRecord(date: Date(), text: text), at: 0)
        if recentEvents.count > 20 {
            recentEvents.removeLast(recentEvents.count - 20)
        }
    }
}