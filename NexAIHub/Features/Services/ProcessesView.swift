import SwiftUI

// MARK: - ProcessesView (M21 phase 3 item 4)

/// Top processes by RAM and CPU, plus what is using the GPU
/// (nvidia-smi), with an "End process" button behind a confirmation
/// (and Face ID when the gate is on). Useful when RAM runs low.
struct ProcessesView: View {
    @EnvironmentObject private var connectionManager: ConnectionManager
    @Environment(\.dismiss) private var dismiss

    @State private var response: ProcessesResponse?
    @State private var error: String?
    @State private var isLoading = false
    @State private var confirmTarget: ProcessEntry?
    @State private var endingPid: Int?
    @State private var endMessage: String?

    var body: some View {
        NavigationStack {
            Group {
                if let response, response.supported {
                    content(response)
                } else if let error {
                    EmptyStateView(systemImage: "exclamationmark.triangle",
                                   title: "No process list",
                                   message: error,
                                   actionTitle: "Retry",
                                   action: { Task { await load() } })
                } else {
                    ProgressView("Reading the laptop…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(AppBackground())
            .navigationTitle("Processes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Haptics.tap()
                        Task { await load() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(isLoading)
                }
            }
            .refreshable { await load() }
            .onAppear { Task { await load() } }
            .confirmationDialog(
                confirmTarget.map {
                    "End \($0.name) (PID \($0.pid))?"
                } ?? "",
                isPresented: Binding(
                    get: { confirmTarget != nil },
                    set: { if !$0 { confirmTarget = nil } }),
                titleVisibility: .visible) {
                    Button("End process", role: .destructive) {
                        if let target = confirmTarget {
                            confirmTarget = nil
                            endProcess(target)
                        }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("The process is killed with taskkill. Unsaved work in it is lost. Windows system processes may simply restart.")
                }
            .overlay(alignment: .bottom) {
                if let endMessage {
                    Text(endMessage)
                        .font(.footnote)
                        .padding(10)
                        .background(.regularMaterial,
                                    in: RoundedRectangle(cornerRadius: 10,
                                                         style: .continuous))
                        .padding(.bottom, Spacing.md)
                        .onAppear {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                                withAnimation { self.endMessage = nil }
                            }
                        }
                }
            }
        }
    }

    private func content(_ response: ProcessesResponse) -> some View {
        List {
            Section {
                ForEach(response.processes) { process in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(process.name)
                                .font(.footnote.weight(.medium))
                                .lineLimit(1)
                            Text("PID \(process.pid)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(String(format: "%.0f MB", process.ramMb))
                                .font(.caption)
                            Text(String(format: "%.0f%% CPU", process.cpuPct))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Button {
                            Haptics.tap()
                            confirmTarget = process
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(Theme.danger)
                        }
                        .buttonStyle(.plain)
                        .disabled(endingPid == process.pid)
                    }
                    .opacity(endingPid == process.pid ? 0.4 : 1)
                }
            } header: {
                Text("Top processes by memory")
            } footer: {
                Text("CPU% is measured over one second and can spike when the list refreshes. Ending a process kills it outright.")
                    .font(.caption2)
            }

            if !response.gpu.isEmpty {
                Section {
                    ForEach(response.gpu) { gpu in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(gpu.name)
                                    .font(.footnote.weight(.medium))
                                    .lineLimit(1)
                                Text("PID \(gpu.pid)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(String(format: "%.0f MB VRAM", gpu.vramMb))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Using the GPU (nvidia-smi)")
                }
            }
        }
    }

    private func endProcess(_ process: ProcessEntry) {
        // M21 phase 3 item 6: end process is a dangerous action.
        BiometricGate.confirm("End \(process.name) (PID \(process.pid))?") {
            endingPid = process.pid
            Task {
                guard let client = connectionManager.client else {
                    endingPid = nil
                    endMessage = "The bridge is offline."
                    return
                }
                do {
                    let result = try await client.processEnd(pid: process.pid)
                    endMessage = result.message ?? (result.ok
                        ? "PID \(process.pid) ended."
                        : "Could not end PID \(process.pid).")
                    await load()
                } catch {
                    endMessage = error.localizedDescription
                }
                endingPid = nil
            }
        }
    }

    private func load() async {
        guard let client = connectionManager.client else {
            error = BridgeError.offline.localizedDescription
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            response = try await client.processes(limit: 15)
            error = nil
        } catch let err as BridgeError {
            error = err.errorDescription ?? err.localizedDescription
        } catch {
            self.error = error.localizedDescription
        }
    }
}