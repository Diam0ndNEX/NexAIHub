import Foundation
import Combine

/// Text handling of the terminal, kept free of UI so it can be tested.
enum TerminalText {
    static let marker = "__NEX_CWD__"

    /// Every command is its own PowerShell. To make `cd` stick, run it in
    /// the last folder and print the new one at the end, keeping the
    /// command's own exit code.
    static func wrap(_ command: String, cwd: String?) -> String {
        var lines: [String] = []
        if let cwd, !cwd.isEmpty {
            lines.append("Set-Location -LiteralPath '\(cwd.replacingOccurrences(of: "'", with: "''"))'")
        }
        lines.append(command)
        lines.append("$nexOk = $?; $nexCode = $LASTEXITCODE")
        lines.append("Write-Output \"\(marker)$((Get-Location).ProviderPath)\"")
        lines.append("if ($nexCode) { exit $nexCode } elseif (-not $nexOk) { exit 1 }")
        return lines.joined(separator: "\n")
    }

    /// Takes the marker line off the output: (text to show, new folder).
    static func split(_ output: String) -> (text: String, cwd: String?) {
        guard let range = output.range(of: marker, options: .backwards) else {
            return (output, nil)
        }
        let rest = output[range.upperBound...]
        let folder = rest.prefix { !$0.isNewline }
            .trimmingCharacters(in: .whitespaces)
        return (String(output[..<range.lowerBound]), folder.isEmpty ? nil : folder)
    }

    private static let ansi = try? NSRegularExpression(
        pattern: "\u{001B}\\[[0-9;?]*[ -/]*[@-~]|\u{001B}[=>]")

    /// Removes colour codes; a line that was redrawn keeps its last state.
    static func clean(_ text: String) -> String {
        var result = text
        if let ansi {
            result = ansi.stringByReplacingMatches(
                in: result, range: NSRange(result.startIndex..., in: result),
                withTemplate: "")
        }
        return result
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .map { line in
                line.components(separatedBy: "\r").last { !$0.isEmpty } ?? ""
            }
            .joined(separator: "\n")
    }
}

/// The terminal session. It lives outside the screen, so switching tabs
/// neither loses the output nor leaves a command stuck on "running".
@MainActor
final class TerminalStore: ObservableObject {
    struct Entry: Identifiable, Hashable {
        let id = UUID()
        var command: String
        var folder: String?
        var output = ""
        var status: String?
        var failed = false
    }

    @Published private(set) var entries: [Entry] = []
    @Published private(set) var running = false
    @Published private(set) var folder: String?
    /// Newest first, in memory only: commands can contain secrets.
    @Published private(set) var history: [String] = []
    /// nil until the laptop has said whether the terminal is on.
    @Published private(set) var enabled: Bool?

    private let connection: ConnectionManager
    private var jobID: String?
    private var lastUse = Date.distantPast

    init(connectionManager: ConnectionManager) {
        connection = connectionManager
    }

    func refreshEnabled() async {
        if let status = try? await connection.call({ try await $0.status() }) {
            enabled = status.terminalEnabled ?? false
        }
    }

    /// Face ID once, then again after five minutes without a command.
    func unlock() async -> Bool {
        if Date().timeIntervalSince(lastUse) > 300 {
            guard await BiometricGate.allow("Use the laptop's terminal") else { return false }
        }
        lastUse = Date()
        return true
    }

    func clear() {
        entries.removeAll { $0.status != nil }
    }

    func run(_ command: String, timeout: Int) async {
        guard !running else { return }
        history.removeAll { $0 == command }
        history.insert(command, at: 0)
        history = Array(history.prefix(50))
        entries.append(Entry(command: command, folder: folder))
        if entries.count > 30 { entries.removeFirst() }
        let index = { [weak self] in self?.entries.indices.last }
        running = true
        defer {
            running = false
            jobID = nil
        }
        do {
            let wrapped = TerminalText.wrap(command, cwd: folder)
            let started = try await connection.call {
                try await $0.terminalRun(command: wrapped, timeoutS: timeout)
            }
            jobID = started.jobId
            var raw = ""
            var offset = 0
            var misses = 0
            while true {
                try await Task.sleep(nanoseconds: 600_000_000)
                let chunk: TerminalOutput
                do {
                    chunk = try await connection.call {
                        try await $0.terminalOutput(jobID: started.jobId, after: offset)
                    }
                    misses = 0
                } catch BridgeError.server(_, let message) {
                    throw BridgeError.server(code: "terminal", message: message)
                } catch {
                    // The command keeps running on the laptop while the
                    // phone is away; give the link a minute to come back.
                    misses += 1
                    if misses > 60 { throw error }
                    continue
                }
                raw += chunk.output
                offset = chunk.total
                let split = TerminalText.split(raw)
                guard let last = index() else { return }
                entries[last].output = TerminalText.clean(split.text)
                    .trimmingCharacters(in: .newlines)
                guard chunk.state == "done" else { continue }
                if let cwd = split.cwd { folder = cwd }
                let code = chunk.exitCode ?? 0
                entries[last].failed = code != 0
                entries[last].status = chunk.cancelled == true ? "stopped"
                    : chunk.timedOut == true ? "stopped after \(timeout) s"
                    : code == 0 ? "done" : "exit \(code)"
                code == 0 ? Haptics.success() : Haptics.error()
                return
            }
        } catch {
            if let last = index() {
                entries[last].status = error.localizedDescription
                entries[last].failed = true
            }
            Haptics.error()
        }
    }

    func stop() async {
        guard let jobID else { return }
        _ = try? await connection.call { try await $0.terminalCancel(jobID: jobID) }
    }
}
