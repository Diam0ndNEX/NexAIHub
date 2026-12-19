import SwiftUI

// MARK: - LogViewerView (M21 phase 2)

/// Full-screen per-service log viewer: live tail while it is open
/// (polls GET /v1/services/<id>/log every 2.5 s and appends), search,
/// copy and share. The inline tail on the service card stays as the
/// quick preview; this is the real viewer.
struct LogViewerView: View {
    let serviceID: String
    let serviceName: String
    @EnvironmentObject private var connectionManager: ConnectionManager
    @Environment(\.dismiss) private var dismiss
    @State private var lines: [String] = []
    @State private var search = ""
    @State private var liveTail = true
    @State private var error: String?
    @State private var loadedPath: String?
    @State private var truncated = false
    @State private var pollTask: Task<Void, Never>?

    private var filtered: [String] {
        let needle = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return lines }
        return lines.filter { $0.localizedCaseInsensitiveContains(needle) }
    }

    var body: some View {
        NavigationStack {
            Group {
                if lines.isEmpty && error == nil {
                    ShimmerRowsView(count: 8).padding(.top, Spacing.md)
                } else if let error, lines.isEmpty {
                    EmptyStateView(systemImage: "doc.text.magnifyingglass",
                                   title: "No log",
                                   message: error,
                                   actionTitle: nil, action: nil)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 1) {
                                ForEach(Array(filtered.enumerated()),
                                        id: \.offset) { index, line in
                                    Text(line)
                                        .font(.system(size: 10.5,
                                                      design: .monospaced))
                                        .frame(maxWidth: .infinity,
                                               alignment: .leading)
                                        .textSelection(.enabled)
                                        .id(index)
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                        }
                        .onChange(of: filtered.count) { _ in
                            // Live tail: keep the newest line visible.
                            if liveTail, let last = filtered.indices.last {
                                proxy.scrollTo(last, anchor: .bottom)
                            }
                        }
                    }
                }
            }
            .navigationTitle("\(serviceName) log")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search, placement: .navigationBarDrawer,
                       prompt: "Search the log")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button {
                            liveTail.toggle()
                            if liveTail {
                                startPolling()
                            } else {
                                pollTask?.cancel()
                            }
                        } label: {
                            Label(liveTail ? "Pause live tail"
                                           : "Resume live tail",
                                  systemImage: liveTail ? "pause.fill"
                                                        : "play.fill")
                        }
                        Button {
                            UIPasteboard.general.string =
                                filtered.joined(separator: "\n")
                            Haptics.tap()
                        } label: {
                            Label("Copy all (\(filtered.count) lines)",
                                  systemImage: "doc.on.doc")
                        }
                        ShareLink(item: filtered.joined(separator: "\n")) {
                            Label("Share", systemImage: "square.and.arrow.up")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Log options")
                }
            }
            .safeAreaInset(edge: .bottom) {
                if error != nil || truncated || loadedPath != nil {
                    HStack(spacing: 8) {
                        if let error {
                            Label(error,
                                  systemImage: "exclamationmark.triangle")
                        }
                        if truncated {
                            Label("showing the last part of a long log",
                                  systemImage: "scissors")
                        }
                        if let loadedPath {
                            Text(loadedPath)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.ultraThinMaterial)
                }
            }
        }
        .onAppear { startPolling() }
        .onDisappear { pollTask?.cancel() }
    }

    private func startPolling() {
        guard let client = connectionManager.client else { return }
        pollTask?.cancel()
        pollTask = Task {
            while !Task.isCancelled {
                do {
                    let log = try await client.serviceLog(id: serviceID,
                                                          lines: 500)
                    lines = log.lines
                    truncated = log.truncated
                    loadedPath = log.log
                    error = log.log == nil
                        ? "This service has no log file configured."
                        : nil
                } catch {
                    self.error = (error as? BridgeError)?.errorDescription
                        ?? error.localizedDescription
                }
                do {
                    try await Task.sleep(nanoseconds: 2_500_000_000)
                } catch {
                    break
                }
            }
        }
    }
}