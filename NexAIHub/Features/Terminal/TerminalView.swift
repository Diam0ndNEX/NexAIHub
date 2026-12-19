import SwiftUI

// MARK: - TerminalView (M19 free terminal)

/// Type a PowerShell command from the phone and see the output. OFF
/// unless the owner set terminal_enabled in the laptop config: anyone
/// holding the token can then run anything on the laptop, so this stays
/// behind the token, Tailscale only, nothing exposed to the internet.
/// Each command asks for confirmation and is logged (never its output).
struct TerminalView: View {
    @EnvironmentObject private var connectionManager: ConnectionManager
    @State private var command = ""
    @State private var timeoutS = 30
    @State private var result: ShellResult?
    @State private var isRunning = false
    @State private var terminalEnabled: Bool?
    @State private var confirming = false
    @State private var loadError: String?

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
        }
        .onAppear { loadStatus() }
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
                        HStack {
                            Stepper("Timeout \(timeoutS) s",
                                    value: $timeoutS, in: 5...300, step: 5)
                                .font(.footnote)
                            Spacer(minLength: 0)
                            Button {
                                Haptics.tap()
                                confirming = true
                            } label: {
                                Label("Run", systemImage: "play.fill")
                                    .font(.footnote.weight(.semibold))
                                    .padding(.horizontal, Spacing.lg)
                                    .padding(.vertical, 8)
                                    .background(Theme.accentGradient,
                                                in: RoundedRectangle(cornerRadius: Radii.button,
                                                                    style: .continuous))
                                    .foregroundStyle(.white)
                            }
                            .buttonStyle(.plain)
                            .disabled(command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                      || isRunning)
                            .opacity(command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                     || isRunning ? 0.45 : 1)
                        }
                        if isRunning {
                            HStack(spacing: 6) {
                                ProgressView()
                                Text("Running on the laptop…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if let result {
                    OutputCard(result: result, title: "Terminal output",
                               onClear: { self.result = nil })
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

    private func run() {
        guard let client = connectionManager.client else { return }
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isRunning = true
        Task {
            defer { isRunning = false }
            do {
                result = try await client.terminal(command: trimmed,
                                                   timeoutS: timeoutS)
            } catch {
                let message = (error as? BridgeError)?.errorDescription
                    ?? error.localizedDescription
                result = ShellResult(ok: false, exitCode: nil,
                                     output: message,
                                     truncated: nil, timedOut: nil,
                                     seconds: nil, name: nil, id: nil)
            }
        }
    }
}