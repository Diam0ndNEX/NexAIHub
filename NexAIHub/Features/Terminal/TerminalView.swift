import SwiftUI

// MARK: - TerminalView (M19 free terminal, M21 phase 2 rework)

/// Type a PowerShell command from the phone and see the output. OFF
/// unless the owner set terminal_enabled in the laptop config.
///
/// M21 phase 2: the output STREAMS while the command runs (the bridge
/// runs it as a job; the app polls for the growing text), there is a
/// Stop button, the last 20 commands are kept in memory for up/down
/// history, "Save as command" puts the text into the command editor,
/// and ANSI escape codes are stripped before display.
struct TerminalView: View {
    @EnvironmentObject private var connectionManager: ConnectionManager
    @State private var command = ""
    @State private var timeoutS = 30
    @State private var output = ""
    @State private var isRunning = false
    @State private var terminalEnabled: Bool?
    @State private var confirming = false
    @State private var loadError: String?
    @State private var runError: String?
    @State private var finished: TerminalOutput?
    // M21 phase 2: in-memory command history (newest first, max 20).
    @State private var history: [String] = []
    @State private var historyIndex: Int?
    @State private var showHistory = false
    @State private var savingAsCommand = false
    @State private var saveAsName = ""
    @State private var saveAsError: String?
    @State private var saveAsSaved = false
    @State private var pollTask: Task<Void, Never>?
    @State private var jobID: String?
    @State private var outputTotal = 0

    private var ansiPattern: NSRegularExpression? {
        // CSI sequences (colors, cursor moves) and other ESC codes.
        try? NSRegularExpression(pattern: "\u{001B}\\[[0-9;?]*[ -/]*[@-~]|"
                                           + "\u{001B}[=>]",
                                 options: [])
    }

    var body: some View {
        NavigationStack {
            Group {
                if terminalEnabled == nil && loadError == nil {
                    ShimmerRowsView(count: 3).padding(.top, Spacing.md)
                } else if terminalEnabled == false {
                    disabledCard
                } else {
                    terminalCard
                }
            }
            .navigationTitle("Terminal")
            .toolbar {
                if terminalEnabled == true {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            Button {
                                showHistory = true
                            } label: {
                                Label("Command history (\(history.count))",
                                      systemImage: "clock.arrow.circlepath")
                            }
                            .disabled(history.isEmpty)
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .accessibilityLabel("Terminal options")
                    }
                }
            }
        }
        .onAppear { loadStatus() }
        .onDisappear { pollTask?.cancel() }
        .sheet(isPresented: $showHistory) { historySheet }
        .sheet(isPresented: $savingAsCommand) { saveAsSheet }
    }

    private func loadStatus() {
        guard let client = connectionManager.client else {
            terminalEnabled = nil
            return
        }
        Task {
            do {
                let status = try await client.status()
                terminalEnabled = status.terminalEnabled ?? false
            } catch {
                loadError = (error as? BridgeError)?.errorDescription
                    ?? error.localizedDescription
            }
        }
    }

    // MARK: - Disabled state

    private var disabledCard: some View {
        ScrollView {
            VStack(spacing: Spacing.md) {
                GlassCard {
                    VStack(alignment: .leading, spacing: Spacing.sm) {
                        Label("Terminal is off", systemImage: "lock.fill")
                            .font(.headline)
                        Text("The terminal lets anyone holding the pairing token run any command on your laptop. It stays off until you turn it on — it is only reachable through the token over Tailscale, nothing is exposed to the internet.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text("To turn it on, edit the bridge config on the laptop (config.json next to the bridge) and set:")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Text("\"terminal_enabled\": true")
                            .font(.system(size: 12, design: .monospaced))
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.quaternary.opacity(0.4),
                                        in: RoundedRectangle(cornerRadius: 8,
                                                            style: .continuous))
                            .textSelection(.enabled)
                        Text("then restart the bridge (ops/start-bridge.ps1).")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal)
            .padding(.bottom, Spacing.lg)
        }
    }

    // MARK: - Enabled state

    private var terminalCard: some View {
        ScrollView {
            VStack(spacing: Spacing.md) {
                GlassCard {
                    VStack(alignment: .leading, spacing: Spacing.sm) {
                        Text("PowerShell on your laptop")
                            .font(.subheadline.weight(.semibold))
                        TextField("e.g. Get-Process | Sort-Object CPU -Descending | Select-Object -First 5",
                                  text: $command, axis: .vertical)
                            .font(.system(size: 12, design: .monospaced))
                            .lineLimit(3...8)
                            .padding(10)
                            .background(.quaternary.opacity(0.4),
                                        in: RoundedRectangle(cornerRadius: 10,
                                                            style: .continuous))
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            // M21 phase 2: up/down arrow history with
                            // a hardware keyboard. onMoveCommand is
                            // macOS-only, so on iOS the keys are
                            // intercepted with onKeyPress; the
                            // "Command history" sheet is the
                            // guaranteed path either way.
                            .onKeyPress(.upArrow) { _ in
                                moveHistory(up: true)
                                return .handled
                            }
                            .onKeyPress(.downArrow) { _ in
                                moveHistory(up: false)
                                return .handled
                            }
                        HStack {
                            Stepper("Timeout \(timeoutS) s",
                                    value: $timeoutS, in: 5...300, step: 5)
                                .font(.footnote)
                            Spacer(minLength: 0)
                            if isRunning {
                                Button {
                                    Haptics.tap()
                                    stop()
                                } label: {
                                    Label("Stop", systemImage: "stop.fill")
                                        .font(.footnote.weight(.semibold))
                                        .padding(.horizontal, Spacing.lg)
                                        .padding(.vertical, 8)
                                        .background(Theme.danger.opacity(0.85),
                                                    in: RoundedRectangle(
                                                        cornerRadius: Radii.button,
                                                        style: .continuous))
                                        .foregroundStyle(.white)
                                }
                                .buttonStyle(.plain)
                            } else {
                                Button {
                                    Haptics.tap()
                                    confirming = true
                                } label: {
                                    Label("Run", systemImage: "play.fill")
                                        .font(.footnote.weight(.semibold))
                                        .padding(.horizontal, Spacing.lg)
                                        .padding(.vertical, 8)
                                        .background(Theme.accentGradient,
                                                    in: RoundedRectangle(
                                                        cornerRadius: Radii.button,
                                                        style: .continuous))
                                        .foregroundStyle(.white)
                                }
                                .buttonStyle(.plain)
                                .disabled(command
                                    .trimmingCharacters(in: .whitespacesAndNewlines)
                                    .isEmpty)
                                .opacity(command
                                    .trimmingCharacters(in: .whitespacesAndNewlines)
                                    .isEmpty ? 0.45 : 1)
                            }
                        }
                        if isRunning {
                            HStack(spacing: 6) {
                                ProgressView()
                                Text("Running on the laptop — output streams below")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if let runError {
                            Label(runError, systemImage: "exclamationmark.triangle")
                                .font(.footnote)
                                .foregroundStyle(Theme.warning)
                        }
                    }
                }
                if !output.isEmpty || isRunning || finished != nil {
                    outputCard
                }
                if let loadError {
                    GlassCard {
                        Label(loadError, systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(Theme.warning)
                    }
                }
            }
            .padding(.horizontal)
            .padding(.bottom, Spacing.lg)
        }
        // Confirm before every command — it runs ON the laptop.
        .alert(isPresented: $confirming) {
            Alert(
                title: Text("Run this on your laptop?"),
                message: Text(command),
                primaryButton: .destructive(Text("Run")) { run() },
                secondaryButton: .cancel()
            )
        }
    }

    private var outputCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                HStack {
                    Text("Output")
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 0)
                    if let finished {
                        Text(statusLine(finished))
                            .font(.caption2)
                            .foregroundStyle(finished.exitCode == 0
                                             ? Theme.success : Theme.warning)
                    }
                    Button {
                        UIPasteboard.general.string = output
                        Haptics.tap()
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.footnote)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Copy output")
                    Button {
                        savingAsCommand = true
                        saveAsName = command
                        saveAsError = nil
                        saveAsSaved = false
                    } label: {
                        Label("Save as command",
                              systemImage: "square.and.arrow.down")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Save as command")
                    Button {
                        output = ""
                        finished = nil
                        outputTotal = 0
                    } label: {
                        Image(systemName: "xmark.circle")
                            .font(.footnote)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear output")
                }
                ScrollView {
                    Text(stripANSI(output))
                        .font(.system(size: 11, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 320)
                .padding(8)
                .background(.quaternary.opacity(0.4),
                            in: RoundedRectangle(cornerRadius: 8,
                                                style: .continuous))
            }
        }
    }

    private func statusLine(_ result: TerminalOutput) -> String {
        if result.cancelled == true { return "stopped" }
        if result.timedOut == true { return "timed out after \(timeoutS) s" }
        if let code = result.exitCode { return "exit \(code)" }
        return "done"
    }

    // MARK: - History (M21 phase 2)

    private var historySheet: some View {
        NavigationStack {
            Group {
                if history.isEmpty {
                    EmptyStateView(systemImage: "clock.arrow.circlepath",
                                   title: "No history yet",
                                   message: "Commands you run from the terminal stay here (in memory only) so you can re-run them.",
                                   actionTitle: nil, action: nil)
                } else {
                    List {
                        ForEach(Array(history.enumerated()), id: \.offset) { _, item in
                            Button {
                                command = item
                                showHistory = false
                                Haptics.tap()
                            } label: {
                                Text(item)
                                    .font(.system(size: 12, design: .monospaced))
                                    .lineLimit(2)
                                    .foregroundStyle(.primary)
                            }
                        }
                        .onDelete { offsets in
                            history.remove(atOffsets: offsets)
                        }
                    }
                }
            }
            .navigationTitle("Command history")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { showHistory = false }
                }
            }
        }
    }

    private func moveHistory(up: Bool) {
        guard !history.isEmpty else { return }
        if up {
            let next = max(0, min((historyIndex ?? history.count) - 1,
                                  history.count - 1))
            historyIndex = next
            command = history[next]
        } else {
            guard let index = historyIndex else { return }
            if index >= history.count - 1 {
                historyIndex = nil
                command = ""
            } else {
                historyIndex = index + 1
                command = history[index + 1]
            }
        }
    }

    private func rememberHistory(_ text: String) {
        history.removeAll { $0 == text }
        history.insert(text, at: 0)
        if history.count > 20 { history = Array(history.prefix(20)) }
        historyIndex = nil
    }

    // MARK: - Save as command (M21 phase 2)

    private var saveAsSheet: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $saveAsName)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                } header: {
                    Text("Save as a command")
                } footer: {
                    Text("The command text is: \(command). Saving needs the same laptop switch as the terminal (commands_editable or terminal_enabled); running existing commands works either way.")
                }
                if let saveAsError {
                    Section {
                        Label(saveAsError, systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(Theme.warning)
                    }
                }
                if saveAsSaved {
                    Section {
                        Label("Saved — it is on the Commands tab.",
                              systemImage: "checkmark.circle")
                            .font(.footnote)
                            .foregroundStyle(Theme.success)
                    }
                }
            }
            .navigationTitle("Save as command")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { savingAsCommand = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { saveAsCommand() }
                        .disabled(saveAsName
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                            .isEmpty)
                }
            }
        }
    }

    private func saveAsCommand() {
        guard let client = connectionManager.client else { return }
        let name = saveAsName.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            do {
                _ = try await client.createCommand(
                    CommandCreateRequest(name: name, command: command,
                                         confirm: false))
                saveAsSaved = true
                Haptics.success()
            } catch {
                saveAsError = (error as? BridgeError)?.errorDescription
                    ?? error.localizedDescription
            }
        }
    }

    // MARK: - Run / stream / stop (M21 phase 2)

    /// M21 phase 3 item 6: the terminal is a dangerous action —
    /// Face ID first (when the gate is on), then the command runs.
    private func run() {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        BiometricGate.confirm("Run a command on the laptop?",
                              then: startRun)
    }

    private func startRun() {
        guard let client = connectionManager.client else { return }
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        rememberHistory(trimmed)
        runError = nil
        finished = nil
        output = ""
        outputTotal = 0
        isRunning = true
        pollTask?.cancel()
        pollTask = Task {
            do {
                let started = try await client.terminalRun(command: trimmed,
                                                          timeoutS: timeoutS)
                jobID = started.jobID
                while !Task.isCancelled {
                    try await Task.sleep(nanoseconds: 800_000_000)
                    guard let currentID = jobID else { break }
                    let chunk = try await client.terminalOutput(
                        jobID: currentID, after: outputTotal)
                    if !chunk.output.isEmpty {
                        output += chunk.output
                        outputTotal = chunk.total
                    }
                    if chunk.state == "done" {
                        finished = chunk
                        isRunning = false
                        if chunk.exitCode == 0 { Haptics.success() }
                        break
                    }
                }
            } catch is CancellationError {
                // The view went away; nothing to report.
            } catch {
                runError = (error as? BridgeError)?.errorDescription
                    ?? error.localizedDescription
                isRunning = false
            }
        }
    }

    private func stop() {
        guard let client = connectionManager.client,
              let currentID = jobID else { return }
        Task {
            _ = try? await client.terminalCancel(jobID: currentID)
        }
    }

    // MARK: - ANSI

    /// Strips terminal colour/control codes so the output is readable
    /// text (M21 phase 2: "ANSI colours stripped or rendered" — we
    /// strip; rendering them would need a full terminal emulator).
    private func stripANSI(_ text: String) -> String {
        var result = text
        if let pattern = ansiPattern {
            result = pattern.stringByReplacingMatches(
                in: result, range: NSRange(result.startIndex..., in: result),
                withTemplate: "")
        }
        // Carriage returns: keep the last write of each line.
        return result
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .map { line in
                var l = line
                while l.hasSuffix("\r") { l.removeLast() }
                return l
            }
            .joined(separator: "\n")
    }
}