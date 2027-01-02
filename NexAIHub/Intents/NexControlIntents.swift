import AppIntents
import Foundation

/// `.result(dialog:)` takes an IntentDialog: string literals convert
/// automatically, but computed strings need this explicit wrapper.
private func intentDialog(_ text: String) -> IntentDialog {
    IntentDialog(stringLiteral: text)
}

// MARK: - Shared bridge access for App Intents (M21 phase 3 item 7)

/// App Intents run outside the app's UI. They read the same stored
/// connections + token the app uses (UserDefaults + Keychain) and
/// build a throwaway BridgeClient, probing the endpoints with a short
/// /ping timeout so the intent works even when the app was never
/// opened in this session. (AskNexRequestStore already assumes
/// in-process access to app state; this is the network half.)
enum NexBridgeAccess {
    static func makeClient() async -> BridgeClient? {
        guard let data = UserDefaults.standard.data(forKey: "connections.list"),
              let connections = try? BridgeJSON.decoder
                .decode([BridgeConnection].self, from: data),
              let connection = connections.first(where: {
                  $0.id.uuidString == UserDefaults.standard
                      .string(forKey: "connections.active")
              }) ?? connections.first,
              let token = KeychainStore.read(account: connection.id.uuidString),
              !token.isEmpty else {
            return nil
        }
        for endpoint in connection.endpoints.sorted(by: { $0.priority < $1.priority }) {
            let scheme = endpoint.scheme ?? "http"
            if (try? await BridgeClient.ping(host: endpoint.host,
                                             port: endpoint.port,
                                             scheme: scheme,
                                             timeout: 2.5, trust: endpoint.trust)) != nil {
                return BridgeClient(host: endpoint.host,
                                    port: endpoint.port,
                                    token: token,
                                    scheme: scheme, trust: endpoint.trust)
            }
        }
        return nil
    }
}

// MARK: - Laptop status

struct LaptopStatusIntent: AppIntent {
    static var title: LocalizedStringResource = "Laptop status"
    static var description = IntentDescription(
        "Model, gateway, RAM, GPU temperature and battery on your laptop.")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let client = await NexBridgeAccess.makeClient() else {
            return .result(dialog: "The laptop did not answer. Check that the bridge is running.")
        }
        do {
            async let statusTask = client.status()
            async let systemTask = client.system()
            async let servicesTask = client.services()
            let status = try await statusTask
            let system = try await systemTask
            let services = try await servicesTask

            var parts: [String] = []
            if let engine = status.lmstudio?.reachable == true
                ? (status.lmstudio?.engine ?? "model server")
                : nil {
                parts.append("Model server up (\(engine))")
            } else {
                parts.append("Model server not reachable")
            }
            if let basalt = services.services.first(where: { $0.id == "basalt" }) {
                parts.append("Basalt: \(basalt.state ?? (basalt.running ? "running" : "stopped"))")
            }
            if let gateway = services.services.first(where: { $0.id == "hermes-gateway" }) {
                parts.append("Hermes gateway: \(gateway.running ? "up" : "down")")
            }
            if let available = system.ramAvailableMb {
                parts.append(String(format: "RAM available %.1f GB",
                                    available / 1024.0))
            }
            if let temp = system.gpu?.tempC {
                parts.append(String(format: "GPU %.0f degrees", temp))
            }
            if let battery = system.battery, let percent = battery.percent {
                let power = battery.onAc == true ? "plugged in" : "on battery"
                parts.append(String(format: "Battery %.0f percent, %@",
                                    percent, power))
            }
            return .result(dialog: intentDialog(
                parts.joined(separator: ". ") + "."))
        } catch {
            return .result(dialog: "Could not read the laptop's status: \(error.localizedDescription)")
        }
    }
}

// MARK: - Restart Basalt

struct RestartBasaltIntent: AppIntent {
    /// Siri on a locked phone must not control the laptop.
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    static var title: LocalizedStringResource = "Restart Basalt"
    static var description = IntentDescription(
        "Restarts the Basalt model server on your laptop.")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let client = await NexBridgeAccess.makeClient() else {
            return .result(dialog: "The laptop did not answer. Check that the bridge is running.")
        }
        do {
            let result = try await client.serviceAction(id: "basalt",
                                                        action: "restart")
            return .result(dialog: intentDialog(
                result.message ?? "Basalt restart requested."))
        } catch {
            return .result(dialog: "Restarting Basalt failed: \(error.localizedDescription)")
        }
    }
}

// MARK: - Restart Hermes gateway

struct RestartGatewayIntent: AppIntent {
    /// Siri on a locked phone must not control the laptop.
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    static var title: LocalizedStringResource = "Restart Hermes gateway"
    static var description = IntentDescription(
        "Restarts the Hermes gateway on your laptop via the Hermes CLI.")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let client = await NexBridgeAccess.makeClient() else {
            return .result(dialog: "The laptop did not answer. Check that the bridge is running.")
        }
        do {
            let result = try await client.serviceAction(id: "hermes-gateway",
                                                        action: "restart")
            return .result(dialog: intentDialog(
                result.message ?? "Hermes gateway restart requested."))
        } catch {
            return .result(dialog: "Restarting the gateway failed: \(error.localizedDescription)")
        }
    }
}

// MARK: - Run speed test

struct RunSpeedTestIntent: AppIntent {
    static var title: LocalizedStringResource = "Run speed test"
    static var description = IntentDescription(
        "Sends one standard prompt to the model and reports the generation speed.")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let client = await NexBridgeAccess.makeClient() else {
            return .result(dialog: "The laptop did not answer. Check that the bridge is running.")
        }
        do {
            _ = try await client.speedTestRun()
            // Poll until the test finishes (the laptop runs it in the
            // background; a real run takes a few seconds).
            var state = try await client.speedTestState()
            var attempts = 0
            while state.running, attempts < 20 {
                try await Task.sleep(nanoseconds: 3_000_000_000)
                state = try await client.speedTestState()
                attempts += 1
            }
            if state.running {
                return .result(dialog: "The speed test is still running — check the NexCore app for the result.")
            }
            if let entry = state.latest, let tps = entry.genTps {
                var message = String(
                    format: "Speed test done: %.0f tokens per second generation.", tps)
                if let slowdown = state.slowdown {
                    message += " \(slowdown.message ?? "The model is slower than usual.")"
                }
                return .result(dialog: intentDialog(message))
            }
            return .result(dialog: "The speed test finished but recorded no numbers: \(state.error ?? "see the app").")
        } catch {
            return .result(dialog: "The speed test failed: \(error.localizedDescription)")
        }
    }
}

// MARK: - Run a saved command

struct RunSavedCommandIntent: AppIntent {
    /// Siri on a locked phone must not control the laptop.
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    static var title: LocalizedStringResource = "Run saved command"
    static var description = IntentDescription(
        "Runs one of your saved NexCore commands on the laptop.")

    @Parameter(title: "Command")
    var commandName: String

    static var parameterSummary: some ParameterSummary {
        Summary("Run \(\.$commandName)")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let client = await NexBridgeAccess.makeClient() else {
            return .result(dialog: "The laptop did not answer. Check that the bridge is running.")
        }
        do {
            let list = try await client.commands()
            let match = list.commands.first {
                $0.name.caseInsensitiveCompare(commandName) == .orderedSame
            } ?? list.commands.first {
                $0.name.localizedCaseInsensitiveContains(commandName)
            }
            guard let command = match else {
                let names = list.commands.map(\.name).sorted()
                return .result(dialog: "No saved command called \"\(commandName)\". Saved: \(names.joined(separator: ", ")).")
            }
            if command.confirm {
                // The same "ask first" the app honours.
                try await requestConfirmation(
                    result: .result(dialog: intentDialog("Run \"\(command.name)\" on the laptop?")))
            }
            let result = try await client.runCommand(id: command.id,
                                                     timeoutS: command.timeoutS)
            if result.ok {
                let head = (result.output ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let snippet = head.count > 300 ? String(head.prefix(300)) + "…" : head
                return .result(dialog: intentDialog(
                    snippet.isEmpty
                        ? "\"\(command.name)\" finished with no output."
                        : "\"\(command.name)\" finished: \(snippet)"))
            }
            return .result(dialog: "\"\(command.name)\" exited with code \(result.exitCode.map(String.init) ?? "?").")
        } catch {
            return .result(dialog: "Running the command failed: \(error.localizedDescription)")
        }
    }
}

// MARK: - Start / stop everything, lock (4.0)

struct StartEverythingIntent: AppIntent {
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    static var title: LocalizedStringResource = "Start everything"
    static var description = IntentDescription(
        "Starts the model and the Hermes services on your laptop.")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let client = await NexBridgeAccess.makeClient() else {
            return .result(dialog: "The laptop did not answer.")
        }
        do {
            let state = try await client.stackRun("start")
            return .result(dialog: intentDialog("Starting \(state.steps.count) services. The model needs a moment to load."))
        } catch {
            return .result(dialog: intentDialog(error.localizedDescription))
        }
    }
}

struct StopEverythingIntent: AppIntent {
    static var authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication
    static var title: LocalizedStringResource = "Stop everything"
    static var description = IntentDescription(
        "Stops the Hermes services and the model on your laptop.")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let client = await NexBridgeAccess.makeClient() else {
            return .result(dialog: "The laptop did not answer.")
        }
        do {
            _ = try await client.stackRun("stop")
            return .result(dialog: "Stopping everything.")
        } catch {
            return .result(dialog: intentDialog(error.localizedDescription))
        }
    }
}

struct LockLaptopIntent: AppIntent {
    static var title: LocalizedStringResource = "Lock laptop"
    static var description = IntentDescription("Locks the Windows screen.")

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let client = await NexBridgeAccess.makeClient() else {
            return .result(dialog: "The laptop did not answer.")
        }
        do {
            let result = try await client.quick("lock")
            return .result(dialog: intentDialog(result.message ?? "Locked"))
        } catch {
            return .result(dialog: intentDialog(error.localizedDescription))
        }
    }
}

// The App Shortcuts themselves live in NexShortcuts (AskNexIntent.swift):
// only one AppShortcutsProvider conformance is allowed per app.
// MARK: - Terminals (5.1)

/// Opens the app with a fresh terminal.
struct OpenTerminalIntent: AppIntent {
    static var title: LocalizedStringResource = "New terminal"
    static var description = IntentDescription("Opens NexCore with a new terminal on your laptop.")
    static var openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        QuickActions.shared.pending = "terminal"
        return .result()
    }
}

/// Starts a command in a terminal of its own. It goes on without the phone,
/// and NexCore tells when it is done.
struct RunInTerminalIntent: AppIntent {
    static var title: LocalizedStringResource = "Run in a terminal"
    static var description = IntentDescription("Starts a command in a new terminal on your laptop. It keeps running there.")

    @Parameter(title: "Command") var command: String
    @Parameter(title: "Folder") var folder: String?

    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let client = await NexBridgeAccess.makeClient() else {
            return .result(dialog: "The laptop did not answer. Check that the bridge is running.")
        }
        do {
            let terminal = try await client.openTerminal(TerminalOpenRequest(cwd: folder, command: command, cols: 100, rows: 30))
            return .result(dialog: intentDialog("It runs in \(terminal.shellName)."))
        } catch {
            return .result(dialog: intentDialog(error.localizedDescription))
        }
    }
}
