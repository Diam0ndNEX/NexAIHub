import Combine
import Foundation
import UIKit

/// One terminal as this device sees it: the picture, and the line to the
/// laptop. The terminal itself lives on the laptop and goes on without us.
@MainActor
final class TerminalSession: ObservableObject, Identifiable {
    let id: String
    let screen: TerminalScreen
    @Published private(set) var info: TerminalInfo
    /// False while the line to the laptop is gone.
    @Published private(set) var live = false
    @Published private(set) var loading = true
    /// Called after the picture has changed.
    var onChange: (() -> Void)?
    /// A bell or a copied text; only for things that happen now.
    var onBell: (() -> Void)?
    var onCopy: ((String) -> Void)?
    var onProblem: ((String) -> Void)?

    private let connection: ConnectionManager
    private var position = 0
    private var stream: Task<Void, Never>?
    private var waiting = ""
    private var sending = false
    private var size: (cols: Int, rows: Int)
    private var sizing: Task<Void, Never>?
    /// Everything up to here was printed before we looked.
    private var past = 0

    init(info: TerminalInfo, connection: ConnectionManager) {
        id = info.id
        self.info = info
        self.connection = connection
        size = (info.cols, info.rows)
        screen = TerminalScreen(cols: info.cols, rows: info.rows)
        past = info.end
    }

    func update(_ info: TerminalInfo) {
        if self.info != info { self.info = info }
    }

    // MARK: Looking

    func watch() {
        guard stream == nil else { return }
        stream = Task { [weak self] in
            var pause: UInt64 = 300_000_000
            while !Task.isCancelled {
                guard let self, let client = self.connection.client else { return }
                do {
                    for try await event in client.streamTerminal(self.id, from: self.position) {
                        if Task.isCancelled { return }
                        pause = 300_000_000
                        if self.take(event) { return }
                    }
                } catch BridgeError.httpStatus(404) {
                    self.live = false
                    return
                } catch {}
                if Task.isCancelled { return }
                self.live = false
                try? await Task.sleep(nanoseconds: pause)
                pause = min(pause * 2, 5_000_000_000)
            }
        }
    }
    func leave() {
        stream?.cancel()
        stream = nil
        live = false
    }

    /// True when there is nothing more to come.
    private func take(_ event: TerminalStreamEvent) -> Bool {
        if !live { live = true }
        switch event {
        case .reset(let modes, let end):
            screen.startOver()
            screen.feed(modes)
            position = end
            if past < end { past = end }
            onChange?()
        case .text(let text, let end):
            let bells = screen.bells
            screen.copied = nil
            screen.feed(text)
            // What was printed before does not ring again.
            let new = position >= past
            position = end
            if new, screen.bells > bells { onBell?() }
            if new, let copied = screen.copied { onCopy?(copied) }
            if position >= past, loading { loaded() }
            onChange?()
        case .state(let info):
            update(info)
            if info.end <= position, loading { loaded() }
        case .over(let info):
            update(info)
            loaded()
            onChange?()
            return true
        }
        return false
    }

    /// What was printed in windows of other sizes is drawn; now ours again.
    private func loaded() {
        loading = false
        fitAgain()
    }
    /// Another device may have made it narrower in the meantime.
    private func fitAgain() {
        guard screen.cols != size.cols || screen.rows != size.rows else { return }
        screen.resize(cols: size.cols, rows: size.rows)
        claimSize()
        onChange?()
    }

    // MARK: Typing

    /// Keeps the order: while one packet is on its way, the next keys gather.
    func type(_ text: String) {
        guard info.running, !text.isEmpty else { return }
        fitAgain()
        waiting += text
        guard !sending else { return }
        sending = true
        Task {
            while !waiting.isEmpty {
                let part = waiting
                waiting = ""
                do {
                    try await connection.call { try await $0.typeInTerminal(id, part) }
                } catch {
                    waiting = ""
                    if !error.isCancelled { onProblem?("Not sent: \(error.localizedDescription)") }
                }
            }
            sending = false
        }
    }
    func press(_ key: TerminalKey, _ mods: KeyModifiers = []) {
        type(TerminalKeys.encode(key, mods, application: screen.applicationCursor))
    }
    func paste(_ text: String) {
        type(TerminalKeys.paste(text, bracketed: screen.bracketedPaste))
    }

    // MARK: Size

    /// The keyboard slides in over several steps; only the last one counts.
    func resize(cols: Int, rows: Int) {
        guard cols != size.cols || rows != size.rows, cols >= 10, rows >= 3, info.running else { return }
        size = (cols, rows)
        // While the past is being drawn its own sizes count.
        if !loading { screen.resize(cols: cols, rows: rows) }
        onChange?()
        sizing?.cancel()
        sizing = Task {
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled else { return }
            try? await connection.call { try await $0.resizeTerminal(id, cols: cols, rows: rows) }
        }
    }
    func claimSize() {
        guard info.running, info.cols != size.cols || info.rows != size.rows else { return }
        let size = size
        Task { try? await connection.call { try await $0.resizeTerminal(id, cols: size.cols, rows: size.rows) } }
    }
    func wipe() async throws {
        try await connection.call { try await $0.clearTerminal(id) }
        // The shell draws its prompt again.
        if !info.busy { type(info.shell == "cmd" ? "cls\r" : "\u{C}") }
    }
}

/// All terminals of the laptop.
@MainActor
final class TerminalStore: ObservableObject {
    @Published private(set) var terminals: [TerminalInfo] = []
    @Published private(set) var shells: [TerminalShell] = []
    @Published private(set) var home = ""
    @Published private(set) var history: [TerminalRun] = []
    @Published private(set) var loaded = false
    @Published private(set) var opening = false
    /// nil until the laptop has said whether the terminal is on.
    @Published private(set) var enabled: Bool?
    /// The bridge on the laptop is older than 5.1.
    @Published private(set) var tooOld = false
    @Published var selectedID: String? {
        didSet {
            UserDefaults.standard.set(selectedID, forKey: "terminal.selected")
            if let selectedID { seen[selectedID] = info(selectedID)?.commands }
            follow()
        }
    }
    /// The second one beside it, on a wide screen.
    @Published var splitID: String? { didSet { follow() } }
    /// Set while the terminal page is on the screen.
    @Published private(set) var visible = false

    let prefs = TerminalPrefs()
    /// How many commands had ended when a terminal was last looked at.
    private var seen: [String: Int] = [:]
    private var sessions: [String: TerminalSession] = [:]
    private let connection: ConnectionManager
    private var lastUse = Date.distantPast
    private var poll: Task<Void, Never>?
    /// The size the next terminal gets.
    var lastSize = (cols: 80, rows: 24)

    init(connectionManager: ConnectionManager) {
        connection = connectionManager
        selectedID = UserDefaults.standard.string(forKey: "terminal.selected")
    }

    /// Face ID once, then again after five minutes without a terminal.
    func unlock() async -> Bool {
        if Date().timeIntervalSince(lastUse) > 300 {
            guard await BiometricGate.allow("Use the laptop's terminal") else { return false }
        }
        lastUse = Date()
        return true
    }
    func used() { lastUse = Date() }

    func info(_ id: String) -> TerminalInfo? { terminals.first { $0.id == id } }
    func session(_ id: String) -> TerminalSession? {
        if let known = sessions[id] { return known }
        guard let info = info(id) else { return nil }
        let new = TerminalSession(info: info, connection: connection)
        new.screen.maxHistory = prefs.history
        sessions[id] = new
        return new
    }
    /// Something ended there while nobody looked.
    func hasNews(_ info: TerminalInfo) -> Bool {
        info.id != selectedID && info.id != splitID && seen[info.id].map { info.commands > $0 } ?? false
    }

    // MARK: The list

    func refresh() async {
        guard connection.linkState.isConnected else { return }
        do {
            let list = try await connection.call { try await $0.terminals() }
            (enabled, tooOld) = (true, false)
            if terminals != list.terminals { terminals = list.terminals }
            if shells != list.shells { shells = list.shells }
            home = list.home
            loaded = true
            for info in list.terminals {
                if seen[info.id] == nil || info.id == selectedID || info.id == splitID { seen[info.id] = info.commands }
                sessions[info.id]?.update(info)
            }
            let ids = Set(list.terminals.map(\.id))
            for (id, session) in sessions where !ids.contains(id) {
                session.leave()
                sessions[id] = nil
            }
            if let selectedID, ids.contains(selectedID) {} else if selectedID != list.terminals.first?.id { selectedID = list.terminals.first?.id }
            if let splitID, !ids.contains(splitID) { self.splitID = nil }
            follow()
        } catch BridgeError.httpStatus(404) {
            tooOld = true
        } catch BridgeError.server(let code, _) {
            if code == "forbidden" { enabled = false }
            if code == "not_found" { tooOld = true }
        } catch {}
    }
    func show() {
        visible = true
        follow()
        poll?.cancel()
        poll = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(nanoseconds: 4_000_000_000)
            }
        }
    }
    func hide() {
        visible = false
        poll?.cancel()
        poll = nil
        follow()
    }
    /// Only what is on the screen is streamed; the rest catches up later.
    private func follow() {
        let wanted = visible ? Set([selectedID, splitID].compactMap { $0 }) : []
        for (id, session) in sessions where !wanted.contains(id) { session.leave() }
        for id in wanted {
            session(id)?.watch()
            session(id)?.claimSize()
        }
    }

    // MARK: Doing

    @discardableResult
    func open(shell: String? = nil, cwd: String? = nil, name: String? = nil, color: String? = nil,
              command: String? = nil, beside: Bool = false) async throws -> TerminalInfo {
        opening = true
        defer { opening = false }
        let wanted = shell ?? (prefs.shell.isEmpty ? nil : prefs.shell)
        let request = TerminalOpenRequest(shell: wanted, name: name, color: color, cwd: cwd, command: command,
                                          cols: lastSize.cols, rows: lastSize.rows)
        let new = try await connection.call { try await $0.openTerminal(request) }
        terminals.append(new)
        seen[new.id] = 0
        if beside { splitID = new.id } else { selectedID = new.id }
        return new
    }
    func close(_ id: String) async throws {
        try await connection.call { try await $0.closeTerminal(id) }
        let index = terminals.firstIndex { $0.id == id }
        sessions[id]?.leave()
        sessions[id] = nil
        terminals.removeAll { $0.id == id }
        if splitID == id { splitID = nil }
        if selectedID == id {
            // The neighbour, as in a browser.
            selectedID = index.flatMap { terminals.indices.contains($0) ? terminals[$0].id : terminals.last?.id }
        }
    }
    func closeOthers(than id: String) async throws {
        for other in terminals where other.id != id { try await close(other.id) }
    }
    func closeEnded() async throws {
        for ended in terminals where !ended.running { try await close(ended.id) }
    }
    func change(_ id: String, name: String? = nil, color: String? = nil, notify: Bool? = nil) async throws {
        let new = try await connection.call {
            try await $0.changeTerminal(id, TerminalChangeRequest(name: name, color: color, notify: notify))
        }
        if let index = terminals.firstIndex(where: { $0.id == id }) { terminals[index] = new }
        sessions[id]?.update(new)
    }
    func duplicate(_ info: TerminalInfo) async throws {
        try await open(shell: info.shell, cwd: info.cwd, color: info.color)
    }
    /// The same shell in the same folder, in the place of one that has ended.
    func restart(_ info: TerminalInfo) async throws {
        let index = terminals.firstIndex { $0.id == info.id }
        let new = try await open(shell: info.shell, cwd: info.cwd, name: info.name, color: info.color)
        try await close(info.id)
        if let index { move(new.id, to: index) }
    }
    func move(_ id: String, to index: Int) {
        guard let from = terminals.firstIndex(where: { $0.id == id }) else { return }
        let info = terminals.remove(at: from)
        terminals.insert(info, at: min(max(index, 0), terminals.count))
        let ids = terminals.map(\.id)
        Task { try? await connection.call { try await $0.arrangeTerminals(ids) } }
    }
    func shift(_ id: String, by step: Int) {
        guard let from = terminals.firstIndex(where: { $0.id == id }) else { return }
        move(id, to: from + step)
    }
    /// The next (1) or previous (-1) terminal, round and round.
    func step(_ by: Int) {
        guard let selectedID, let index = terminals.firstIndex(where: { $0.id == selectedID }), terminals.count > 1 else { return }
        self.selectedID = terminals[(index + by + terminals.count) % terminals.count].id
    }
    func loadHistory() async {
        if let new = try? await connection.call({ try await $0.terminalHistory() }) { history = new }
    }
    func forgetHistory() async throws {
        try await connection.call { try await $0.clearTerminalHistory() }
        history = []
    }
    /// Puts a file from this device into the terminal's folder and types its path.
    func upload(_ file: URL, name: String, to id: String) async throws -> TerminalUpload {
        let opened = file.startAccessingSecurityScopedResource()
        defer { if opened { file.stopAccessingSecurityScopedResource() } }
        let done = try await connection.call { try await $0.uploadToTerminal(id, name: name, file: file) }
        if let session = session(id) { session.type(TerminalKeys.quoted(done.path, shell: session.info.shell) + " ") }
        return done
    }
    func download(_ path: String, from id: String) async throws -> URL {
        try await connection.call { try await $0.downloadFromTerminal(id, path: path) }
    }
}
