import SwiftUI

// MARK: - CommandsView (M19 saved commands)

/// Saved commands from the laptop's commands.json shown as buttons.
/// Tapping sends only the command's id (never the text) and shows the
/// output here. Commands flagged "confirm" ask first.
struct CommandsView: View {
    @EnvironmentObject private var commandStore: CommandStore
    @State private var confirming: CommandInfo?

    var body: some View {
        NavigationStack {
            Group {
                if let error = commandStore.error, commandStore.commands.isEmpty {
                    EmptyStateView(systemImage: "wifi.exclamationmark",
                                   title: "Can't reach the bridge",
                                   message: error,
                                   actionTitle: "Try again",
                                   action: { Task { await commandStore.refresh() } })
                } else {
                    content
                }
            }
            .navigationTitle("Commands")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await commandStore.refresh() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("Refresh")
                }
            }
        }
        .onAppear { Task { await commandStore.refresh() } }
        .alert(item: $confirming) { command in
            Alert(
                title: Text("Run \"\(command.name)\"?"),
                message: Text("This runs on your laptop. Timeout: \(command.timeoutS) seconds."),
                primaryButton: .destructive(Text("Run")) {
                    Task { await commandStore.run(id: command.id) }
                },
                secondaryButton: .cancel()
            )
        }
    }

    private var content: some View {
        ScrollView {
            VStack(spacing: Spacing.md) {
                if let configError = commandStore.configError {
                    GlassCard {
                        Label(configError, systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(Theme.warning)
                    }
                }
                if commandStore.commands.isEmpty {
                    EmptyStateView(
                        systemImage: "scroll",
                        title: "No commands yet",
                        message: "Add commands to commands.json on the laptop (see commands.example.json), then refresh.")
                } else {
                    LazyVStack(spacing: Spacing.sm) {
                        ForEach(commandStore.commands) { command in
                            CommandButton(command: command,
                                          running: commandStore.runningID == command.id,
                                          onTap: {
                                              if command.confirm {
                                                  confirming = command
                                              } else {
                                                  Task { await commandStore.run(id: command.id) }
                                              }
                                          })
                        }
                    }
                    if let result = commandStore.lastResult,
                       let runID = commandStore.lastRunID,
                       commandStore.commands.contains(where: { $0.id == runID }) {
                        OutputCard(result: result,
                                   title: commandStore.commands
                                       .first(where: { $0.id == runID })?.name ?? "Output",
                                   onClear: { commandStore.clearResult() })
                    }
                }
            }
            .padding(.horizontal)
            .padding(.bottom, Spacing.lg)
        }
    }
}

// MARK: - CommandButton

private struct CommandButton: View {
    let command: CommandInfo
    let running: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: {
            Haptics.tap()
            onTap()
        }) {
            HStack(spacing: Spacing.sm) {
                Image(systemName: command.confirm
                      ? "questionmark.circle" : "play.circle")
                    .font(.title3)
                    .foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(command.name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(command.confirm
                         ? "asks before running · \(command.timeoutS)s timeout"
                         : "\(command.timeoutS)s timeout")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if running {
                    ProgressView()
                } else {
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(Spacing.md)
            .background(.ultraThinMaterial,
                        in: RoundedRectangle(cornerRadius: Radii.card,
                                            style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Radii.card, style: .continuous)
                    .strokeBorder(Theme.cardStroke, lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
        .disabled(running)
        .accessibilityLabel("\(command.name)\(command.confirm ? ", asks before running" : "")")
    }
}

// MARK: - OutputCard (shared with Terminal)

struct OutputCard: View {
    let result: ShellResult
    let title: String
    var onClear: (() -> Void)? = nil

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: Spacing.sm) {
                HStack {
                    Label(title, systemImage: "terminal")
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 0)
                    HStack(spacing: 6) {
                        if result.timedOut == true {
                            PillBadge(text: "timed out",
                                      systemImage: "clock.badge.exclamationmark",
                                      tint: Theme.warning)
                        } else if result.ok {
                            PillBadge(text: "ok",
                                      systemImage: "checkmark.circle.fill",
                                      tint: Theme.success)
                        } else {
                            PillBadge(text: "exit \(result.exitCode.map(String.init) ?? "?")",
                                      systemImage: "xmark.circle.fill",
                                      tint: Theme.danger)
                        }
                        if result.truncated == true {
                            PillBadge(text: "trimmed", tint: Theme.warning)
                        }
                        if let onClear {
                            Button(action: onClear) {
                                Image(systemName: "xmark")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear output")
                        }
                    }
                }
                ScrollView {
                    Text(result.output ?? "(no output)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 240)
                .padding(8)
                .background(.quaternary.opacity(0.4),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                if let seconds = result.seconds {
                    Text("ran in \(String(format: "%.1f", seconds)) s")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }
}