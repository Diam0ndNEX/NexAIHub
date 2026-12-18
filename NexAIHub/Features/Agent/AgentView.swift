import SwiftUI

// MARK: - AgentView

/// Agent tab (M14): talk to Hermes through the bridge relay.
/// Send a prompt, watch the gateway frames stream in as steps, answer
/// approvals and browse past sessions. All state lives in AgentStore.
struct AgentView: View {
    @EnvironmentObject private var agentStore: AgentStore
    @EnvironmentObject private var connectionManager: ConnectionManager

    @State private var prompt = ""
    @FocusState private var promptFocused: Bool

    var body: some View {
        NavigationStack {
            List {
                if let error = agentStore.error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                            .font(.callout)
                    }
                }

                Section("New task") {
                    TextField("What should Hermes do?", text: $prompt, axis: .vertical)
                        .lineLimit(1...4)
                        .focused($promptFocused)
                    HStack {
                        Button {
                            let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !text.isEmpty else { return }
                            prompt = ""
                            Task { await agentStore.sendTask(prompt: text) }
                        } label: {
                            Label("Send", systemImage: "paperplane.fill")
                        }
                        .disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  || agentStore.isSending
                                  || connectionManager.client == nil)

                        if agentStore.approvals.first?.sessionID != nil
                            || agentStore.selectedSessionID != nil {
                            Button(role: .destructive) {
                                Task { await agentStore.interrupt() }
                            } label: {
                                Label("Stop", systemImage: "stop.fill")
                            }
                        }
                        Spacer()
                        if agentStore.isFeeding {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                }

                if !agentStore.approvals.isEmpty {
                    Section("Waiting for you") {
                        ForEach(agentStore.approvals) { approval in
                            VStack(alignment: .leading, spacing: 6) {
                                if let command = approval.command {
                                    Text(command)
                                        .font(.system(.body, design: .monospaced))
                                        .textSelection(.enabled)
                                }
                                if let description = approval.description,
                                   description != approval.command {
                                    Text(description)
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                }
                                HStack {
                                    Button {
                                        Task { await agentStore.respond(approval: approval,
                                                                        choice: "approve") }
                                    } label: {
                                        Label("Approve", systemImage: "checkmark.circle")
                                    }
                                    .buttonStyle(.borderedProminent)
                                    Button {
                                        Task { await agentStore.respond(approval: approval,
                                                                        choice: "deny") }
                                    } label: {
                                        Label("Deny", systemImage: "xmark.circle")
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }

                Section {
                    if agentStore.events.isEmpty {
                        Text("No steps yet. Send a task to watch Hermes work.")
                            .foregroundStyle(.secondary)
                            .font(.callout)
                    } else {
                        ForEach(agentStore.events.reversed()) { event in
                            Label {
                                Text(AgentEventSummary.text(for: event))
                                    .font(.callout)
                                    .textSelection(.enabled)
                            } icon: {
                                Text("#\(event.id)")
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("Live steps")
                        Spacer()
                        if agentStore.isFeeding {
                            Text("streaming")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("Sessions") {
                    Button {
                        Task { await agentStore.refreshSessions() }
                    } label: {
                        Label(agentStore.isLoadingSessions
                              ? "Loading…" : "Load history",
                              systemImage: "arrow.clockwise")
                    }
                    .disabled(agentStore.isLoadingSessions
                              || connectionManager.client == nil)

                    ForEach(agentStore.sessions) { session in
                        Button {
                            agentStore.selectedSessionID =
                                agentStore.selectedSessionID == session.id ? nil : session.id
                            if agentStore.selectedSessionID != nil {
                                Task { await agentStore.refreshMessages() }
                            } else {
                                agentStore.clearMessages()
                            }
                        } label: {
                            HStack {
                                Image(systemName: agentStore.selectedSessionID == session.id
                                      ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(agentStore.selectedSessionID == session.id
                                                     ? Color.accentColor : Color.secondary)
                                Text(session.title ?? session.id)
                                    .foregroundStyle(.primary)
                                Spacer()
                            }
                        }
                    }
                }

                if !agentStore.messages.isEmpty {
                    Section("Messages") {
                        ForEach(Array(agentStore.messages.enumerated()), id: \.offset) { _, message in
                            VStack(alignment: .leading, spacing: 2) {
                                Text((message.role ?? "?").uppercased())
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Text(message.content ?? "")
                                    .font(.callout)
                                    .textSelection(.enabled)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .navigationTitle("Agent")
            .task {
                agentStore.startFeed()
                await agentStore.refreshSessions()
            }
            .onDisappear {
                agentStore.stopFeed()
            }
            .onChange(of: agentStore.selectedSessionID) { _, _ in
                Task { await agentStore.refreshMessages() }
            }
        }
    }
}