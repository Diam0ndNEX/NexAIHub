import SwiftUI
import UIKit

struct LogHit: Codable, Hashable {
    var service: String
    var name: String
    var line: String
}
struct LogSearchResult: Codable, Hashable {
    var results: [LogHit]
    var more: Bool
}
struct LogInfo: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    var path: String?
    var size: Int?
    var modified: Double?
    var errors: Int
    var warnings: Int
    var lastError: String?
}
struct LogList: Codable { var logs: [LogInfo] }
struct LaptopReport: Codable { var text: String }

extension BridgeClient {
    func logs() async throws -> LogList {
        try await send(LogList.self, method: "GET", path: "/v1/logs", timeoutOverride: 40)
    }
    func allErrors() async throws -> LogSearchResult {
        try await send(LogSearchResult.self, method: "GET", path: "/v1/logs/search?errors=1&limit=300", timeoutOverride: 40)
    }
    func report() async throws -> LaptopReport {
        try await send(LaptopReport.self, method: "GET", path: "/v1/report", timeoutOverride: 60)
    }
}

/// Which lines matter; the laptop counts by the same words.
enum LogLevel {
    case bad, warn, plain

    private static let badWords = try? NSRegularExpression(pattern: #"\b(error|fatal|panicked|panic|traceback|exception|critical|failed|failure)\b"#, options: .caseInsensitive)
    private static let warnWords = try? NSRegularExpression(pattern: #"\b(warn|warning)\b"#, options: .caseInsensitive)
    /// "0 errors" and "failed=0" are good news.
    private static let fine = try? NSRegularExpression(
        pattern: #"\b(no|0|without)\s+(error|failure|exception|failed|warning)s?\b|\b(error|errors|failed|failure|failures|exception)["']?\s*[=:]\s*["']?(none|null|0|false|no)\b"#,
        options: .caseInsensitive)

    static func of(_ line: String) -> LogLevel {
        func all(_ text: String) -> NSRange { NSRange(text.startIndex..., in: text) }
        let rest = fine?.stringByReplacingMatches(in: line, range: all(line), withTemplate: "") ?? line
        if badWords?.firstMatch(in: rest, range: all(rest)) != nil { return .bad }
        return warnWords?.firstMatch(in: rest, range: all(rest)) != nil ? .warn : .plain
    }

    @MainActor
    static func color(_ line: String) -> Color {
        switch of(line) {
        case .bad: Theme.danger
        case .warn: Theme.warning
        case .plain: .primary
        }
    }
}

/// Every log of the laptop: which ones have errors, and a search in all.
struct LogSearchView: View {
    @EnvironmentObject private var connection: ConnectionManager
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var result: LogSearchResult?
    @State private var logs: [LogInfo]?
    @State private var error: String?
    @State private var busy = false
    @State private var onlyErrors = false

    private struct Wish: Equatable {
        var text: String
        var errors: Bool
    }
    private struct Hits: Identifiable {
        var name: String
        var lines: [String]
        var id: String { name }
    }

    private var groups: [Hits] {
        var order: [String] = [], all: [String: [String]] = [:]
        for hit in result?.results ?? [] {
            if all[hit.name] == nil { order.append(hit.name) }
            all[hit.name, default: []].append(TerminalText.clean(hit.line))
        }
        return order.map { Hits(name: $0, lines: all[$0] ?? []) }
    }
    private var looking: Bool { onlyErrors || !search.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        NavigationStack {
            List {
                if let error { Notice(level: "bad", text: error).listRowBackground(Theme.surface) }
                if looking { found } else { overview }
            }
            .scrollContentBackground(.hidden)
            .nexCanvas()
            .overlay { empty }
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search all logs")
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .task(id: Wish(text: search, errors: onlyErrors)) { await look() }
            .loads { await load() }
            .refreshable { await load() }
            .navigationTitle("Logs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    @ViewBuilder
    private var overview: some View {
        if let logs {
            Section {
                ForEach(logs) { log in
                    NavigationLink { LogScreen(serviceID: log.id, serviceName: Format.shortName(log.name)) } label: { LogRow(log: log) }
                }
            } footer: { Text("Counted in the newest part of each log.") }
                .listRowBackground(Theme.surface)
            Section {
                Button { onlyErrors = true } label: {
                    HStack(spacing: Spacing.sm) {
                        IconTile(icon: "exclamationmark.triangle.fill", tint: Theme.danger)
                        Text("All errors together").foregroundStyle(Color.primary)
                    }
                }
                NavigationLink { TimelineScreen() } label: {
                    HStack(spacing: Spacing.sm) {
                        IconTile(icon: "clock.fill", tint: Theme.blue)
                        Text("Timeline: what happened")
                    }
                }
                NavigationLink { ActivityLogView() } label: {
                    HStack(spacing: Spacing.sm) {
                        IconTile(icon: "iphone", tint: Theme.violet)
                        Text("What the app did")
                    }
                }
                ReportButton()
            }
            .listRowBackground(Theme.surface)
        }
    }

    @ViewBuilder
    private var found: some View {
        if onlyErrors {
            Button("Back to all logs", systemImage: "chevron.left") { onlyErrors = false }.listRowBackground(Theme.surface)
        }
        ForEach(groups) { group in
            Section("\(group.name), \(group.lines.count)") {
                ForEach(Array(group.lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .contextMenu { Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = line } }
                }
            }
            .listRowBackground(Theme.surface)
        }
        if result?.more == true {
            Text("There is more. Search for something longer.").font(.footnote).foregroundStyle(.secondary).listRowBackground(Color.clear)
        }
    }

    @ViewBuilder
    private var empty: some View {
        if looking {
            if busy && result == nil { ProgressView() } else if let result, result.results.isEmpty {
                EmptyStateView(systemImage: "doc.text", title: onlyErrors ? "No errors" : "No match",
                               message: onlyErrors ? "No log has one right now." : "No log contains “\(search)”.")
            }
        } else if logs == nil && error == nil {
            ProgressView()
        }
    }

    private func load() async {
        do {
            logs = try await connection.call { try await $0.logs() }.logs
            error = nil
        } catch BridgeError.server(let code, _) where code == "not_found" {
            logs = []
            error = "Nex Bridge on the laptop is older than 5.3. The search works, the overview needs the update in Settings > Updates."
        } catch {
            if !error.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func look() async {
        let needle = search.trimmingCharacters(in: .whitespaces)
        guard looking else { return result = nil }
        try? await Task.sleep(nanoseconds: 300_000_000)
        guard !Task.isCancelled else { return }
        busy = true
        defer { busy = false }
        do {
            let errors = onlyErrors
            let fresh = try await connection.call { client in
                if errors { return try await client.allErrors() }
                return try await client.searchLogs(needle)
            }
            result = errors && !needle.isEmpty
                ? LogSearchResult(results: fresh.results.filter { $0.line.localizedCaseInsensitiveContains(needle) }, more: fresh.more) : fresh
            error = nil
        } catch {
            if !error.isCancelled { self.error = error.localizedDescription }
        }
    }
}

private struct LogRow: View {
    let log: LogInfo

    private var tint: Color { log.errors > 0 ? Theme.danger : log.warnings > 0 ? Theme.warning : Theme.success }
    private var detail: String {
        var parts: [String] = []
        if let size = log.size { parts.append(FileLook.size(size)) }
        if let time = log.modified { parts.append(Format.ago(time)) }
        return parts.isEmpty ? "Not written yet" : parts.joined(separator: ", ")
    }

    var body: some View {
        HStack(alignment: .top, spacing: Spacing.sm) {
            IconTile(icon: log.errors > 0 ? "exclamationmark.triangle.fill" : "doc.text.fill", tint: tint)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(Format.shortName(log.name)).font(.body.weight(.medium))
                    Spacer(minLength: Spacing.xs)
                    if log.errors > 0 {
                        Text(log.errors == 1 ? "1 error" : "\(log.errors) errors").font(.caption.weight(.semibold)).foregroundStyle(Theme.danger)
                    }
                }
                Text(detail).font(.caption).foregroundStyle(.secondary)
                if let last = log.lastError {
                    Text(TerminalText.clean(last)).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// Collects the report, shows it, and only then hands it on.
struct ReportButton: View {
    @EnvironmentObject private var connection: ConnectionManager
    @EnvironmentObject private var toaster: Toaster
    @State private var report: String?
    @State private var busy = false

    var body: some View {
        Button(action: collect) {
            HStack(spacing: Spacing.sm) {
                IconTile(icon: "lifepreserver", tint: Theme.teal)
                Text("Report for finding a fault").foregroundStyle(Color.primary)
                Spacer(minLength: 0)
                if busy { ProgressView() }
            }
        }
        .disabled(busy)
        .sheet(isPresented: $report.isSet()) {
            NavigationStack {
                ScrollView {
                    Text(report ?? "")
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Spacing.sm)
                }
                .nexCanvas()
                .navigationTitle("Report")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Close") { report = nil } }
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button("Copy", systemImage: "doc.on.doc") {
                            UIPasteboard.general.string = report
                            toaster.show("Copied")
                        }
                        HandOverButton(name: "NexCore report.txt") { report ?? "" }
                    }
                }
            }
            .modifier(SheetLook())
        }
    }

    private func collect() {
        busy = true
        Task {
            defer { busy = false }
            do {
                let text = try await connection.call { try await $0.report() }.text
                let app = ActivityLog.shared.recent(150).joined(separator: "\n")
                report = "App \(Versioning.appVersionBuild), \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)\n\(text)\n\n== The app, the last 150 lines ==\n\(app)"
            } catch { toaster.show(error) }
        }
    }
}
