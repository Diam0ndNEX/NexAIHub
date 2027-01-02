import XCTest
import SwiftUI
@testable import NexAIHub

/// The app against the real bridge (started by build.yml with --fake-llm
/// and two harmless fake services). A unit test with made-up JSON can't
/// notice that both sides disagree; this can. Skipped where no such bridge
/// is running.
@MainActor
final class LiveBridgeTests: XCTestCase {
    static let port = 8799
    static let token = "ci-only-token"
    private var stores: AppStores!

    override func setUp() async throws {
        guard (try? await BridgeClient.ping(host: "127.0.0.1", port: Self.port, timeout: 20)) != nil else {
            throw XCTSkip("no test bridge")
        }
        stores = AppStores()
        for old in stores.connection.connections { stores.connection.removeConnection(id: old.id) }
        stores.connection.addConnection(
            name: "Test laptop", endpoints: [Endpoint(kind: .lan, host: "127.0.0.1", port: Self.port)],
            token: Self.token)
        await stores.connection.probe()
        XCTAssertTrue(stores.connection.linkState.isConnected)
    }

    private var client: BridgeClient {
        BridgeClient(host: "127.0.0.1", port: Self.port, token: Self.token)
    }

    private func wait(_ what: String, seconds: Double = 90, until done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < end else { return XCTFail("timed out: \(what)") }
            // The Mac's network can drop for a moment; the app itself also
            // tries again by itself (ConnectionManager.start).
            if case .offline = stores.connection.linkState { await stores.connection.probe() }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    func testEveryAnswerDecodes() async throws {
        let status = try await client.status()
        XCTAssertEqual(status.version, Versioning.appVersion)
        _ = try await client.system()
        _ = try await client.systemHistory(seconds: 60)
        let services = try await client.services()
        XCTAssertEqual(services.services.count, 4)
        _ = try await client.commands()
        _ = try await client.commandHistory()
        _ = try await client.schedules()
        _ = try await client.power()
        _ = try await client.modelSpeed()
        _ = try await client.speedTestState()
        _ = try await client.watchdog()
        _ = try await client.ntfy()
        _ = try await client.processes()
        _ = try await client.securityDevices()
        _ = try await client.keepAwake()
        _ = try await client.jobs()
        _ = try await client.stack()
        _ = try await client.timeline()
        let automations = try await client.automations()
        XCTAssertGreaterThan(automations.when.count, 5)
        _ = try await client.searchLogs("a")
        for try await sample in client.systemStream() {
            XCTAssertNotNil(sample.t)
            break
        }
        let usage = try await client.usage()
        XCTAssertEqual(usage.days.count, 14)
        let checkup = try await client.checkup()
        XCTAssertFalse(checkup.checks.isEmpty)
        _ = try await client.updates()
        _ = try await client.updatesCheck()
        var updates = try await client.updates()
        for _ in 0..<60 where updates.checking {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            updates = try await client.updates()
        }
        XCTAssertEqual(updates.components.map(\.id), ["basalt", "hermes", "bridge"])
        XCTAssertEqual(updates.components.last?.current, Versioning.appVersion)
        _ = try await client.clipboard()
        _ = try await client.serviceLog(id: "fake1")
        let backup = try await client.backupExport()
        let restored = try await client.backupImport(backup)
        XCTAssertTrue(restored.ok)
        let invite = try await client.invite(name: "Second")
        let second = BridgeClient(host: "127.0.0.1", port: Self.port, token: invite.token)
        _ = try await second.status()
    }

    func testSettingsWriteBack() async throws {
        let rule = WatchdogServiceRule(enabled: true, maxRestartsPerHour: 7)
        let saved = try await client.watchdogUpdate(
            WatchdogUpdateRequest(services: ["fake1": rule], gpuAlertC: 80))
        XCTAssertEqual(saved.services["fake1"]?.maxRestartsPerHour, 7)
        XCTAssertEqual(saved.gpuAlertC, 80)
        let command = try await client.createCommand(
            CommandCreateRequest(name: "Say hi", command: "echo hi", cwd: "/tmp"))
        let cleared = try await client.updateCommand(id: command.id, CommandUpdateRequest(cwd: ""))
        XCTAssertNil(cleared.cwd)
        let result = try await client.runCommand(id: command.id)
        XCTAssertEqual(result.output?.trimmingCharacters(in: .whitespacesAndNewlines), "hi")
        _ = try await client.deleteCommand(id: command.id)
    }

    func testTerminalStreams() async throws {
        let job = try await client.terminalRun(command: "echo from-the-terminal")
        var output = ""
        for _ in 0..<50 {
            let chunk = try await client.terminalOutput(jobID: job.jobId, after: 0)
            output = chunk.output
            if chunk.state == "done" { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertTrue(output.contains("from-the-terminal"))
    }

    /// 5.1: real consoles, several at once, that go on without the app.
    func testTerminals() async throws {
        let store = stores.terminal
        for old in try await client.terminals().terminals { try await client.closeTerminal(old.id) }
        await store.refresh()
        XCTAssertEqual(store.enabled, true)
        XCTAssertFalse(store.shells.isEmpty)
        UserDefaults.standard.set("Terminal", forKey: "run.part")
        let router = AppRouter()
        let phone = CGSize(width: 402, height: 874)
        try await draw(AnyView(RunView()), named: "terminal-empty", size: phone, dark: true, router: router)

        store.lastSize = (60, 20)
        let first = try await store.open(name: "One")
        store.show()
        let one = try XCTUnwrap(store.session(first.id))
        try await wait("prompt") { !one.screen.allText.isEmpty }
        // The folder sticks, input is asked for, keys work.
        one.type("cd /tmp && tty && read -p 'Name? ' x && echo \"Hi-$x\"\r")
        try await wait("question") { one.screen.allText.contains("Name? ") && one.screen.allText.contains("/dev/") }
        one.type("grün\r")
        try await wait("answer") { one.screen.allText.contains("Hi-grün") }
        try await wait("folder") { one.info.cwd.hasSuffix("/tmp") }

        let second = try await store.open(name: "Two", color: "blue")
        XCTAssertEqual(store.selectedID, second.id)
        let two = try XCTUnwrap(store.session(second.id))
        try await wait("prompt") { !two.screen.allText.isEmpty }
        // The first one goes on while nobody looks at it.
        try await client.typeInTerminal(first.id, "sleep 1; echo background-$((40+2))\r")
        let art = """
        clear; printf '\\033[1;31mred\\033[0m \\033[32mgreen\\033[0m \\033[44;97m blue \\033[0m \\033[38;5;208morange\\033[0m \\033[3;4mitalic\\033[0m\\n'; \
        printf '┌────┬────┐\\n│ ab │ 日 │\\n├────┼────┤\\n│ 👍 │ ü  │\\n╰────┴────╯ ╔══╗ ▁▂▃▄▅▆▇█ ░▒▓\\n'; printf '\\033]9;4;1;60\\007'; sleep 6
        """
        two.type(art + "\r")
        try await wait("picture") { two.screen.allText.contains("red green") }
        try await wait("progress") { two.info.progress?.percent == 60 }
        try await draw(AnyView(RunView()), named: "terminal", size: phone, dark: true, router: router)
        try await draw(AnyView(RunView()), named: "terminal-light", size: phone, dark: false, router: router)
        store.prefs.columns = 100
        store.prefs.inputLine = true
        store.prefs.themeID = "paper"
        try await draw(AnyView(RunView()), named: "terminal-100-columns", size: phone, dark: true, router: router)
        store.prefs.columns = 0
        store.prefs.inputLine = false
        store.prefs.themeID = "basalt"
        store.splitID = first.id
        try await draw(AnyView(RunView()), named: "terminal-ipad", size: CGSize(width: 1210, height: 834), dark: true, router: router)
        store.splitID = nil
        XCTAssertGreaterThan(two.info.cols, 30)
        for (name, view) in [("terminal-settings", AnyView(TerminalSettings(prefs: store.prefs))), ("terminal-all", AnyView(TerminalOverview())),
                             ("terminal-saved", AnyView(TerminalSaved(cwd: "/tmp") { _, _ in }))] {
            try await draw(view, named: name, size: phone, dark: true, router: router)
        }

        store.show()
        store.selectedID = first.id
        try await wait("what happened meanwhile") { one.screen.allText.contains("background-42") }
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("from phone.txt")
        try Data("abc".utf8).write(to: copy)
        let sent = try await store.upload(copy, name: "from phone.txt", to: first.id)
        let back = try await store.download(sent.name, from: first.id)
        XCTAssertEqual(try String(contentsOf: back, encoding: .utf8), "abc")
        store.shift(second.id, by: -1)
        XCTAssertEqual(store.terminals.map(\.id), [second.id, first.id])
        try await store.change(second.id, name: "Renamed")
        await store.refresh()
        XCTAssertEqual(store.info(second.id)?.label, "Renamed")
        _ = try await client.terminalHistory()
        try await store.close(second.id)
        XCTAssertEqual(store.selectedID, first.id)
        one.type("\u{3}")
        one.type("exit 3\r")
        try await wait("end") { store.info(first.id)?.running == false || one.info.exitCode == 3 }
        try await store.closeEnded()
        try await store.closeOthers(than: "")
        XCTAssertTrue(store.terminals.isEmpty)
        store.hide()
        UserDefaults.standard.removeObject(forKey: "run.part")
    }

    func testAutomations() async throws {
        let rule = AutomationRequest(name: "Test", when: "terminal_done", then: "notify", message: "Done")
        try await client.addAutomation(rule)
        var list = try await client.automations().automations
        let made = try XCTUnwrap(list.last)
        XCTAssertEqual(made.when, "terminal_done")
        try await client.setAutomation(made.id, enabled: false)
        list = try await client.automations().automations
        XCTAssertEqual(list.last?.enabled, false)
        try await draw(AnyView(AutomationsView()), named: "automations-one", size: CGSize(width: 402, height: 874), dark: true, router: AppRouter())
        try await client.deleteAutomation(made.id)
        list = try await client.automations().automations
        XCTAssertTrue(list.isEmpty)
    }

    func testStartAndStopEverything() async throws {
        let laptop = stores.laptop
        try await laptop.run("start")
        try await wait("start") { laptop.stack?.running == false }
        XCTAssertEqual(laptop.stack?.ok, true, "\(laptop.stack?.steps ?? [])")
        try await laptop.run("stop")
        try await wait("stop") { laptop.stack?.running == false }
        XCTAssertEqual(laptop.stack?.ok, true, "\(laptop.stack?.steps ?? [])")
    }

    func testChatGetsItsWholeAnswer() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("chats-\(UUID().uuidString).json")
        let chat = ChatStore(connectionManager: stores.connection, fileURL: file)
        let id = chat.newChat()
        XCTAssertTrue(chat.send("Hello there", in: id))
        try await wait("reply") { chat.activeID == nil }
        let reply = try XCTUnwrap(chat.conversation(id)?.messages.last)
        XCTAssertEqual(reply.state, .done)
        XCTAssertFalse(reply.content.isEmpty)
        XCTAssertNotNil(reply.stats?.tokensPerS)
        // And it is still there after a restart of the app.
        let again = ChatStore(connectionManager: stores.connection, fileURL: file)
        XCTAssertEqual(again.conversations.first?.messages.count, 2)
    }

    // MARK: Model (6.0)

    /// Another context, tried for real, and back again.
    func testModelSettings() async throws {
        let model = stores.model
        await model.refresh()
        XCTAssertFalse(model.tooOld)
        let basalt = try XCTUnwrap(model.active)
        XCTAssertEqual(basalt.model?.name, "Qwen4 35B")
        func context() -> String? { model.info?.engines.first?.settings.first { $0.key == "max-context" }?.value }
        XCTAssertEqual(context(), "262144")
        XCTAssertNotNil(basalt.settings.first { $0.key == "brand-new-thing" }, "what only this version knows")
        XCTAssertEqual(model.info?.models.count, 2)
        _ = try await client.serviceAction(id: "basalt", action: "start")
        for value in ["65536", "262144"] {
            try await model.change("basalt", EngineChange(values: ["max-context": value]))
            try await wait("the model with \(value)") { !model.busy && context() == value }
            XCTAssertEqual(model.run?.ok, true, model.run?.message ?? "")
        }
        try await model.change("basalt", EngineChange(values: ["max-context": "999999"]))
        try await wait("going back") { model.run?.running == false }
        XCTAssertEqual(model.run?.ok, false)
        try await draw(AnyView(ModelView()), named: "model-running", size: CGSize(width: 402, height: 874), dark: true, router: AppRouter())
        _ = try await client.serviceAction(id: "basalt", action: "stop")
    }

    // MARK: Screens

    /// Draws every screen with live data on iPhone and iPad sizes, in both
    /// appearances. A missing environment object or a layout loop crashes
    /// here instead of on the phone. The pictures land in the test results.
    func testEveryScreenDraws() async throws {
        // With a model that runs and numbers that came in, as on a real evening.
        _ = try await client.serviceAction(id: "basalt", action: "start")
        stores.system.addConsumer()
        defer { stores.system.removeConsumer() }
        try await wait("the first numbers") { self.stores.system.latest != nil }
        await stores.laptop.refreshAll()
        await stores.services.refresh()
        await stores.commands.refresh()
        await stores.model.refresh()
        XCTAssertFalse(stores.model.tooOld)
        XCTAssertEqual(stores.services.services.count, 4, "the screens would be drawn empty")
        XCTAssertNotNil(stores.laptop.stack)
        let router = AppRouter()
        let id = stores.chat.newChat()
        if stores.chat.send("Show me a short list", in: id) {
            try await wait("reply") { self.stores.chat.activeID == nil }
        }
        let screens: [(String, AnyView)] = [
            ("now", AnyView(NowView())), ("model", AnyView(ModelView())), ("engine", AnyView(NavigationStack { EngineSettingsView(engineID: "basalt") })), ("laptop", AnyView(LaptopView())),
            ("services", AnyView(NavigationStack { ServicesPage() })), ("controls", AnyView(NavigationStack { ControlsPage() })),
            ("service", AnyView(NavigationStack { ServiceScreen(serviceID: "fake1") })),
            ("log", AnyView(NavigationStack { LogScreen(serviceID: "fake1", serviceName: "Fake") })),
            ("monitor", AnyView(NavigationStack { MonitorPage() })), ("run", AnyView(RunView())),
            ("chat", AnyView(ChatListView())), ("settings", AnyView(SettingsView())),
            ("search", AnyView(CommandPalette())), ("checkup", AnyView(CheckupView())),
            ("laptop-files", AnyView(FilesView())), ("screen", AnyView(LaptopScreenView())),
            ("projects", AnyView(ProjectsView())), ("inside", AnyView(InsideView())),
            ("automations", AnyView(AutomationsView())), ("log-search", AnyView(LogSearchView())),
            ("speedtest", AnyView(SpeedTestView())), ("processes", AnyView(ProcessesView())),
            ("timeline", AnyView(NavigationStack { TimelineScreen() })),
            ("connect", AnyView(ConnectView(prefill: nil, onDone: nil))),
            ("shell", AnyView(AppShell())),
        ]
        for (name, screen) in screens {
            for dark in [true, false] {
                try await draw(screen, named: "\(name)-\(dark ? "dark" : "light")",
                               size: CGSize(width: 402, height: 874), dark: dark, router: router)
            }
            try await draw(screen, named: "\(name)-ipad", size: CGSize(width: 1210, height: 834),
                           dark: true, router: router)
        }
        for page in SettingsPage.allCases {
            router.settingsPath = [page]
            try await draw(AnyView(SettingsView()), named: "settings-\(page.rawValue)",
                           size: CGSize(width: 402, height: 874), dark: true, router: router)
        }
        _ = try await client.serviceAction(id: "basalt", action: "stop")
    }

    /// 4.3: the model makes files, scripts wait for the owner.
    func testChatMakesFiles() async throws {
        let chat = ChatStore(connectionManager: stores.connection,
                             fileURL: FileManager.default.temporaryDirectory
                                .appendingPathComponent("chats-\(UUID().uuidString).json"))
        chat.makesFiles = true
        let id = chat.newChat()
        XCTAssertTrue(chat.send("Make a page", in: id))
        try await wait("page") { chat.activeID == nil }
        var reply = try XCTUnwrap(chat.conversation(id)?.messages.last)
        XCTAssertEqual(reply.steps?.compactMap(\.path), ["page.html"])
        XCTAssertEqual(reply.stats?.contextTokens, 70)
        let page = try await client.downloadChatFile(chat: id, path: "page.html")
        XCTAssertEqual(page.lastPathComponent, "page.html")
        XCTAssertTrue(try String(contentsOf: page, encoding: .utf8).contains("Grüß dich"))

        func script(_ answer: String) async throws {
            XCTAssertTrue(chat.send("Make a zip", in: id))
            func waiting() -> ChatStep? {
                chat.conversation(id)?.messages.last?.steps?.first { $0.state == "waiting" }
            }
            try await wait("question") { waiting() != nil }
            let step = try XCTUnwrap(waiting())
            XCTAssertTrue(step.code?.contains("zipfile") == true)
            if answer == "allow" {
                try await draw(AnyView(NavigationStack {
                    ChatScreen(id: id, preparedDraft: .constant(nil)).environmentObject(chat)
                }), named: "chat-approval", size: CGSize(width: 402, height: 874), dark: true,
                               router: AppRouter())
            }
            let message = try XCTUnwrap(chat.conversation(id)?.messages.last)
            try await chat.answer(step, of: message, in: id, answer)
            try await wait("script") { chat.activeID == nil }
            reply = try XCTUnwrap(chat.conversation(id)?.messages.last)
        }
        try await script("deny")
        XCTAssertEqual(reply.steps?.map(\.state), ["refused"])
        try await script("allow")
        XCTAssertEqual(reply.steps?.compactMap(\.path), ["archive.zip"])
        try await draw(AnyView(NavigationStack {
            ChatScreen(id: id, preparedDraft: .constant(nil)).environmentObject(chat)
        }), named: "chat-files", size: CGSize(width: 402, height: 874), dark: true, router: AppRouter())

        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("a;b".utf8).write(to: local)
        let attached = try await chat.upload(local, named: "My list.csv", to: id)
        XCTAssertEqual(attached.text, "a;b")
        let files = try await client.chatFiles(chat: id)
        XCTAssertEqual(Set(files.map(\.path)), ["page.html", "archive.zip", "My list.csv"])
        let all = try await client.downloadAllChatFiles(chat: id, name: "All.zip")
        XCTAssertGreaterThan(try Data(contentsOf: all).count, 100)

        // Edit a question: everything after it is replaced.
        let question = try XCTUnwrap(chat.conversation(id)?.messages.first)
        XCTAssertTrue(chat.send("Something else", replacing: question.id, in: id))
        try await wait("edited") { chat.activeID == nil }
        XCTAssertEqual(chat.conversation(id)?.messages.count, 2)
        chat.delete(id)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let left = try await client.chatFiles(chat: id)
        XCTAssertTrue(left.isEmpty)
        _ = try await client.laptopFolders()
    }

    /// 5.2: every folder of the laptop, with everything one can do there.
    func testFilesOnTheLaptop() async throws {
        let disk = stores.disk
        var said: [(String, Bool)] = []
        disk.onDone = { said.append(($0, $1)) }
        disk.showHidden = false
        await disk.loadPlaces()
        XCTAssertNil(disk.problem)
        let home = try XCTUnwrap(disk.places?.places.first { $0.name == "Home" }?.path)
        XCTAssertFalse(try XCTUnwrap(disk.places?.drives).isEmpty)
        let ground = try await disk.make("nexcore-test-\(UUID().uuidString.prefix(8))", in: home, file: false).path
        defer { Task { try? await client.diskStart(DiskWorkRequest(action: "delete", paths: [ground], forever: true)) } }

        func settled(_ what: String) async throws {
            try await wait(what, seconds: 30) { disk.works.isEmpty && !said.isEmpty }
            XCTAssertEqual(said.last?.1, false, said.last?.0 ?? "")
            said = []
        }
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("eins\r\nzwei\r\n".utf8).write(to: local)
        try await disk.upload([(local, "Grüße & mehr.txt"), (local, ".hidden")], to: ground)
        let a = try await disk.make("a", in: ground, file: false).path
        var listing = try await disk.list(ground)
        XCTAssertEqual(disk.shown(listing, filter: "").map(\.name), ["a", "Grüße & mehr.txt"])
        XCTAssertEqual(disk.recent.first, ground)
        let file = LaptopPath.join(ground, "Grüße & mehr.txt")
        let copy = try await client.diskDownload(file)
        XCTAssertEqual(try Data(contentsOf: copy), try Data(contentsOf: local))

        // Edit, and notice a change made meanwhile.
        let text = try await client.diskText(file)
        XCTAssertEqual(text.text, "eins\nzwei\n")
        XCTAssertTrue(text.crlf)
        func save(_ words: String, seen: Double) async throws -> DiskText {
            try await client.diskSave(DiskTextSave(path: file, text: words, encoding: text.encoding, crlf: text.crlf,
                                                   modified: seen, anyway: false))
        }
        let new = try await save("drei\n", seen: text.modified)
        XCTAssertEqual(new.size, 6)
        do {
            _ = try await save("vier\n", seen: text.modified - 10)
            XCTFail("an old version was written over a newer one")
        } catch BridgeError.server(let code, _) { XCTAssertEqual(code, "changed") }

        disk.carried = .init(paths: [file], moving: false)
        try await disk.putDown(in: a)
        XCTAssertNil(disk.carried)
        try await settled("copy")
        try await disk.start(DiskWorkRequest(action: "zip", paths: [a], to: ground))
        try await settled("zip")
        try await disk.rename(a, to: "b")
        listing = try await disk.list(ground)
        XCTAssertEqual(disk.shown(listing, filter: "").map(\.name), ["b", "a.zip", "Grüße & mehr.txt"])
        var found: DiskWork?
        try await disk.look(DiskWorkRequest(action: "search", paths: [ground], text: "DREI", inside: true)) { found = $0 }
        XCTAssertEqual(found?.results.compactMap(\.hit?.line), [1, 1])
        try await disk.look(DiskWorkRequest(action: "sizes", paths: [ground])) { found = $0 }
        XCTAssertEqual(found?.state, "done")
        XCTAssertFalse(try XCTUnwrap(found?.largest).isEmpty)
        try await disk.start(DiskWorkRequest(action: "delete", paths: [file]))
        try await settled("delete")
        let gone = try? await client.diskInfo(file)
        XCTAssertNil(gone)

        let path = Binding<[FilePlace]>.constant([])
        let screens: [(String, AnyView)] = [
            ("files-folder", AnyView(NavigationStack { FolderScreen(folder: ground, path: path, close: {}) })),
            ("files-sizes", AnyView(NavigationStack { SizesScreen(folder: ground, path: path) })),
            ("files-search", AnyView(NavigationStack { FileSearchScreen(folder: ground, text: "a", path: path) })),
            ("files-editor", AnyView(TextFileEditor(path: LaptopPath.join(LaptopPath.join(ground, "b"), "Grüße & mehr.txt")))),
            ("files-root", AnyView(NavigationStack { FolderScreen(folder: "/", path: path, close: {}) })),
        ]
        for (name, screen) in screens {
            try await draw(screen, named: name, size: CGSize(width: 402, height: 874), dark: true, router: AppRouter())
        }
    }

    /// 5.2: pictures of the screen arrive, and the mouse gets through.
    func testLaptopScreen() async throws {
        let screen = ScreenStore()
        var problems: [String] = []
        screen.onProblem = { problems.append($0) }
        screen.start(stores.connection)
        defer { screen.stop() }
        try await wait("picture", seconds: 30) { screen.whole != nil }
        XCTAssertEqual(screen.size, CGSize(width: 1600, height: 1000))
        XCTAssertNil(screen.blocked)
        let first = screen.whole?.image
        screen.send(.move(CGPoint(x: 0.5, y: 0.5)), .move(CGPoint(x: 0.6, y: 0.5)))
        screen.click("right")
        screen.send(.type("Grüße"), .press("c", ["ctrl"]))
        try await wait("next picture", seconds: 30) { screen.whole?.image !== first }
        // Zoomed in: only that part, sharper.
        screen.show(CGRect(x: 0.5, y: 0.25, width: 0.25, height: 0.25), points: 400)
        try await wait("part", seconds: 30) { screen.detail != nil }
        XCTAssertEqual(screen.detail?.part.minX ?? 0, 0.5, accuracy: 0.001)
        await screen.loadScreens()
        XCTAssertEqual(screen.info?.screens.count, 1)
        XCTAssertEqual(problems, [])

        let keys = ScreenKeys()
        keys.held = ["ctrl"]
        keys.type("C", on: screen)
        XCTAssertTrue(keys.held.isEmpty)
        let canvas = ScreenCanvasView(store: screen)
        canvas.frame = CGRect(x: 0, y: 0, width: 400, height: 700)
        canvas.layoutIfNeeded()
        XCTAssertTrue(canvas.canBecomeFirstResponder)
    }

    /// The whole page, as it is opened by hand: it has to ask, connect, and
    /// really show the picture.
    func testLaptopScreenIsVisible() async throws {
        UserDefaults.standard.set(true, forKey: "screen.helpSeen")
        // Nobody answers Face ID in the simulator.
        let gate = BiometricGate.isEnabled
        BiometricGate.isEnabled = false
        defer { BiometricGate.isEnabled = gate }
        let sizes: [(String, CGSize)] = [("screen-live", CGSize(width: 402, height: 874)),
                                         ("screen-live-wide", CGSize(width: 1210, height: 834))]
        for (name, size) in sizes {
            let screen = ScreenStore()
            let image = try await draw(AnyView(LaptopScreenView(store: screen)), named: name, size: size, dark: true,
                                       router: AppRouter()) { screen.whole != nil }
            XCTAssertNil(screen.problem)
            // The pretended desktop is blue, and nothing else on this page is.
            let blue = try share(of: image) { $0.b > 70 && Int($0.b) > Int($0.r) + 25 }
            XCTAssertGreaterThan(blue, 0.08, "the picture can't be seen")
        }
    }

    private func share(of image: UIImage, where fits: ((r: UInt8, g: UInt8, b: UInt8)) -> Bool) throws -> Double {
        let picture = try XCTUnwrap(image.cgImage)
        let width = 200, height = 200
        var points = [UInt8](repeating: 0, count: width * height * 4)
        let context = try XCTUnwrap(CGContext(
            data: &points, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
        let hits = stride(from: 0, to: points.count, by: 4).filter { fits((points[$0], points[$0 + 1], points[$0 + 2])) }
        return Double(hits.count) / Double(width * height)
    }

    /// 5.3: all logs at one glance, only the errors, and the report.
    func testLogsAndReport() async throws {
        let logs = try await client.logs().logs
        XCTAssertFalse(logs.isEmpty)
        let errors = try await client.allErrors()
        XCTAssertTrue(errors.results.allSatisfy { LogLevel.of($0.line) == .bad })
        let report = try await client.report().text
        XCTAssertTrue(report.contains("== Checkup =="))
        XCTAssertTrue(report.contains("== Services =="))
        try await draw(AnyView(LogSearchView()), named: "logs", size: CGSize(width: 402, height: 874), dark: true, router: AppRouter())
        try await draw(AnyView(NavigationStack { TimelineScreen() }), named: "timeline", size: CGSize(width: 402, height: 874), dark: true, router: AppRouter())
    }

    /// 5.3: every page of "Inside the laptop", and a rule about a number.
    /// 5.4: days, apps and windows, brightness and power.
    func testDaysAppsAndDisplay() async throws {
        let days = try await client.usage(days: 30).days
        XCTAssertEqual(days.count, 30)
        XCTAssertNotNil(days.last?.onS)
        let apps = try await client.inside(LaptopApps.self, "apps").apps
        XCTAssertEqual(apps.count, 3)
        let windows = try await client.inside(LaptopWindows.self, "windows").windows
        XCTAssertEqual(windows.map(\.front), [true, false])
        let started = try await client.startApp(apps[0].id)
        XCTAssertTrue(started.ok)
        let closed = try await client.window(WindowAction(id: windows[0].id, action: "close"))
        XCTAssertTrue(closed.ok)
        let display = try await client.inside(LaptopDisplay.self, "display")
        XCTAssertEqual(display.modes.map(\.id), ["saver", "balanced", "fast"])
        let set = try await client.setDisplay(DisplayChange(brightness: 30, mode: "saver"))
        XCTAssertTrue(set.ok)
    }

    /// 5.4: backups by plan, taking back, older versions, asking about a file.
    func testKeepsUndoAndAsking() async throws {
        let disk = stores.disk
        await disk.loadPlaces()
        let home = try XCTUnwrap(disk.places?.places.first { $0.name == "Home" }?.path)
        let ground = try await disk.make("nexcore-test-\(UUID().uuidString.prefix(8))", in: home, file: false).path
        defer { Task { try? await client.diskStart(DiskWorkRequest(action: "delete", paths: [ground], forever: true)) } }
        let from = try await disk.make("from", in: ground, file: false).path
        let to = try await disk.make("to", in: ground, file: false).path
        let file = try await disk.make("note.txt", in: from, file: true).path

        // A text and what was in it before.
        for words in ["one", "two"] {
            let now = try await client.diskText(file)
            _ = try await client.diskSave(DiskTextSave(path: file, text: words, encoding: now.encoding, crlf: now.crlf, modified: now.modified, anyway: false))
        }
        let versions = try await client.textVersions(file)
        XCTAssertEqual(versions.count, 2)
        let before = try await client.textVersion(try XCTUnwrap(versions.first).id, of: file)
        XCTAssertEqual(before, "one")

        // A new name, taken back.
        try await disk.rename(file, to: "other.txt")
        let steps = try await client.undoSteps()
        let step = try XCTUnwrap(steps.first)
        XCTAssertEqual(step.what, "note.txt")
        try await draw(AnyView(NavigationStack { UndoView() }), named: "files-undo", size: CGSize(width: 402, height: 874), dark: true, router: AppRouter())
        try await disk.takeBack(step.id)
        try await wait("undo", seconds: 20) { disk.works.isEmpty }
        let back = try await client.diskInfo(file)
        XCTAssertEqual(back.name, "note.txt")

        // A plan, run by hand.
        try await client.addKeep(FolderKeepRequest(name: "Notes", paths: [from], to: to, mode: "weekly", at: "20:00", day: 0, copies: 2))
        let plans = try await client.keeps()
        let plan = try XCTUnwrap(plans.first { $0.name == "Notes" })
        _ = try await client.runKeep(plan.id)
        var done = plan
        for _ in 0..<60 {
            let all = try await client.keeps()
            done = all.first { $0.id == plan.id } ?? done
            if !done.running, done.lastRun != nil { break }
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        XCTAssertEqual(done.lastOk, true, done.lastMessage)
        XCTAssertEqual(done.made.map(\.there), [true])
        try await draw(AnyView(KeepsSheet()), named: "files-keeps", size: CGSize(width: 402, height: 874), dark: true, router: AppRouter())
        try await draw(AnyView(NewKeepView()), named: "files-keeps-new", size: CGSize(width: 402, height: 874), dark: true, router: AppRouter())
        try await draw(AnyView(FolderPicker(title: "Choose") { _ in }), named: "files-picker", size: CGSize(width: 402, height: 874), dark: true, router: AppRouter())
        let left = try await client.deleteKeep(plan.id)
        XCTAssertFalse(left.contains { $0.id == plan.id })

        // The model gets the file and answers.
        let item = DiskItem(name: "note.txt", path: file, size: 3)
        try await draw(AnyView(AskFileView(item: item, done: {})), named: "files-ask", size: CGSize(width: 402, height: 874), dark: true, router: AppRouter())
        try await wait("free", seconds: 40) { self.stores.chat.activeID == nil }
        let chat = try await AskFileView.start(item, "What is in it?", chat: stores.chat, connection: stores.connection)
        try await wait("answer", seconds: 60) { self.stores.chat.activeID == nil }
        let messages = try XCTUnwrap(stores.chat.conversation(chat)).messages
        XCTAssertEqual(messages.first?.attachments.first?.text, "two")
        XCTAssertFalse(try XCTUnwrap(messages.last).content.isEmpty)
    }

    /// 5.4: a device that may only look.
    func testOnlyLooking() async throws {
        let name = "Guest \(UUID().uuidString.prefix(4))"
        _ = try await client.invite(name: name, onlyLook: true)
        let devices = try await client.securityDevices().devices
        let guest = try XCTUnwrap(devices.first { $0.name == name })
        XCTAssertTrue(guest.onlyLooks)
        let changed = try await client.setRights(guest.id, onlyLook: false).devices
        XCTAssertEqual(changed.first { $0.id == guest.id }?.onlyLooks, false)
        let deeds = try await client.deviceDeeds()
        XCTAssertTrue(deeds.contains { $0.text == "Added a device" && $0.ok })
        try await draw(AnyView(NavigationStack { DeviceLogView() }), named: "settings-device-log", size: CGSize(width: 402, height: 874), dark: true, router: AppRouter())
        _ = try await client.securityRemove(id: guest.id)
    }

    func testInsideTheLaptop() async throws {
        let battery = try await client.inside(LaptopBattery.self, "battery")
        XCTAssertEqual(battery.healthPct, 92.8)
        XCTAssertEqual(battery.history.compactMap(\.date).count, battery.history.count)
        let problems = try await client.inside(LaptopProblems.self, "problems").problems
        XCTAssertEqual(problems.map(\.count), [1, 2, 1])
        let part1 = try await client.inside(LaptopAbout.self, "about")
        XCTAssertEqual(part1.memory.count, 2)
        let part2 = try await client.inside(LaptopPrograms.self, "programs")
        XCTAssertEqual(part2.programs.count, 2)
        let part3 = try await client.inside(LaptopProgramUpdates.self, "updates")
        XCTAssertEqual(part3.updates.first?.id, "Git.Git")
        let part4 = try await client.inside(WindowsServices.self, "services")
        XCTAssertEqual(part4.services.count, 2)
        let part5 = try await client.inside(StartupItems.self, "startup")
        XCTAssertEqual(part5.items.map(\.isOurs), [false, true])
        let part6 = try await client.inside(LaptopNetwork.self, "network")
        XCTAssertEqual(part6.devices.map(\.online), [true, true, false])
        let part7 = try await client.networkSpeed()
        XCTAssertEqual(part7.pingMs, 9)
        let port = Self.port
        let part8 = try await client.inside(LaptopPorts.self, "ports")
        XCTAssertTrue(part8.ports.contains { $0.port == port })
        let done = try await client.windowsService(WindowsServiceAction(id: "Spooler", action: "restart"))
        XCTAssertTrue(done.ok)
        for page in InsidePage.allCases {
            try await draw(AnyView(NavigationStack { InsidePageView(page: page, close: {}) }), named: "inside-\(page.rawValue)",
                           size: CGSize(width: 402, height: 874), dark: true, router: AppRouter())
        }

        var rule = AutomationRequest(name: "", when: "number", then: "notify")
        rule.metric = "gpu_temp"
        rule.above = true
        rule.value = 85
        rule.minutes = 5
        try await client.addAutomation(rule)
        let list = try await client.automations()
        let mine = try XCTUnwrap(list.automations.first { $0.metric == "gpu_temp" })
        XCTAssertEqual(mine.value, 85)
        XCTAssertGreaterThan(list.numbers?.count ?? 0, 5)
        try await draw(AnyView(AutomationsView()), named: "automations-number", size: CGSize(width: 402, height: 874), dark: true, router: AppRouter())
        try await client.deleteAutomation(mine.id)
    }

    /// 5.2: a project with a change, from the phone into a commit.
    func testProjects() async throws {
        let home = try await client.diskPlaces().places.first { $0.name == "Home" }?.path ?? ""
        let ground = LaptopPath.join(home, "nexcore-git-\(UUID().uuidString.prefix(8))")
        let made = try await client.terminal(command: """
            mkdir -p '\(ground)/demo' && cd '\(ground)/demo' && git init -q -b main && git config user.name T \
            && git config user.email t@example.com && printf 'one\\n' > 'a b.txt' && printf 'two\\n' > c.txt
            """)
        XCTAssertTrue(made.ok, made.output ?? "")
        let projects = stores.projects
        try await projects.folder(ground, add: true)
        let id = try XCTUnwrap(projects.list?.projects.first { $0.path.hasPrefix(ground) }?.id)
        try await projects.load(id)
        XCTAssertEqual(projects.open[id]?.files?.map(\.path), ["a b.txt", "c.txt"])
        let diff = try await client.projectDiff(id, file: "a b.txt")
        XCTAssertEqual(diff.text, "+one\n")
        let said = try await projects.act(id, ProjectAction(action: "commit", message: "First", files: ["a b.txt"]))
        XCTAssertEqual(said, "Committed.")
        XCTAssertEqual(projects.open[id]?.commits?.map(\.message), ["First"])
        XCTAssertEqual(projects.list?.projects.first { $0.id == id }?.changes, 1)
        do {
            _ = try await client.projectBuilds(id)
            XCTFail("it is not on GitHub")
        } catch BridgeError.server(_, let message) { XCTAssertEqual(message, "This project is not on GitHub.") }
        try await draw(AnyView(ProjectsView()), named: "projects-list", size: CGSize(width: 402, height: 874), dark: true, router: AppRouter())
        try await projects.folder(ground, add: false)
        _ = try await client.diskStart(DiskWorkRequest(action: "delete", paths: [ground], forever: true))
    }

    /// 4.6: a photo reaches the model, also without "Make files".
    func testPicture() async throws {
        let chat = ChatStore(connectionManager: stores.connection,
                             fileURL: FileManager.default.temporaryDirectory
                                .appendingPathComponent("chats-\(UUID().uuidString).json"))
        chat.makesFiles = false
        chat.writesTitles = false
        defer { chat.makesFiles = true }
        let id = chat.newChat()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 4000, height: 3000), format: format)
            .pngData { UIColor.systemTeal.setFill(); $0.fill(CGRect(x: 0, y: 0, width: 4000, height: 3000)) }
        let ready = try XCTUnwrap(PictureStore.prepare(photo).flatMap(UIImage.init(data:)))
        XCTAssertEqual(ready.size, CGSize(width: 1600, height: 1200))
        let picture = try await chat.uploadPicture(photo, named: "Lake.heic", to: id)
        XCTAssertEqual(picture.path, "Lake.jpg")
        XCTAssertTrue(picture.isPicture)
        XCTAssertTrue(chat.send("What is this?", attachments: [picture], in: id))
        try await wait("reply") { chat.activeID == nil }
        let reply = try XCTUnwrap(chat.conversation(id)?.messages.last)
        XCTAssertTrue(reply.content.hasPrefix("I see 1: data:image/jpeg"), reply.content)
        let context = try await chat.countContext(of: id, draft: "")
        XCTAssertEqual(zip(context.pieces, context.count.counts).first { $0.0.part == .pictures }?.1,
                       ContextPiece.pictureTokens)
        try await draw(AnyView(NavigationStack {
            ChatScreen(id: id, preparedDraft: .constant(nil)).environmentObject(chat)
        }), named: "chat-picture", size: CGSize(width: 402, height: 874), dark: true, router: AppRouter())
        chat.delete(id)
    }

    /// 4.5: the speed chart was empty: its bars had no width.
    func testSpeedChartHasBars() async throws {
        let requests = (0..<20).map {
            ModelSpeedSample(t: 1_798_000_000 + Double($0) * 60, ppTps: 2900, tgTps: 60 + Double($0),
                             accPct: 60, promptTokens: 3000, outputTokens: 400)
        }
        XCTAssertEqual(SpeedChart.bars(requests, .writing).last?.value, 79)
        let drawn = try await draw(AnyView(SpeedChart(requests: requests).padding()), named: "speed-chart",
                                   size: CGSize(width: 402, height: 400), dark: true, router: AppRouter())
        let image = try XCTUnwrap(drawn.cgImage)
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = try XCTUnwrap(CGContext(
            data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let coloured = stride(from: 0, to: pixels.count, by: 4).filter {
            Int(pixels[$0]) - Int(pixels[$0 + 2]) > 40
        }.count
        XCTAssertGreaterThan(Double(coloured) / Double(width * height), 0.03, "the bars can't be seen")
    }

    /// 4.5: opening a service cancelled the request that was running, and two
    /// services could not be restarted at the same time.
    func testServicesStayUpToDate() async throws {
        let services = ServiceStore(connectionManager: stores.connection)
        services.addConsumer()          // Control
        try await Task.sleep(nanoseconds: 1_000_000)
        services.addConsumer()          // a service is opened
        services.removeConsumer()
        services.removeConsumer()
        try await Task.sleep(nanoseconds: 1_000_000)
        services.addConsumer()
        defer { services.removeConsumer() }
        try await wait("list") { services.services.count == 4 }
        XCTAssertNil(services.error)
        async let first = services.perform(id: "fake1", action: "start")
        async let second = services.perform(id: "fake2", action: "start")
        try await wait("both") { services.busy.count == 2 }
        let started = await (first, second)
        XCTAssertTrue(started.0 && started.1, "\(services.failures)")
        let one = try XCTUnwrap(services.services.first { $0.id == "fake1" })
        XCTAssertEqual(services.state(of: one), "ready")
        let stopped = await services.perform(id: "fake1", action: "stop")
        XCTAssertTrue(stopped, "\(services.failures)")
        XCTAssertEqual(services.services.first { $0.id == "fake1" }.map(services.state), "stopped")
        _ = await services.perform(id: "fake2", action: "stop")
        let log = try await client.serviceLog(id: "bridge", lines: 50)
        XCTAssertNotNil(log.log)
        XCTAssertEqual(services.services.first { $0.id == "bridge" }?.hasLog, true)
    }

    /// 4.4: counting, shortening, titles, duplicates.
    func testContextAndShortening() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("chats-\(UUID().uuidString).json")
        let chat = ChatStore(connectionManager: stores.connection, fileURL: file)
        chat.makesFiles = true
        chat.writesTitles = true
        let id = chat.newChat()
        XCTAssertTrue(chat.send("First question", in: id))
        try await wait("reply") { chat.activeID == nil }
        try await wait("title") { chat.conversation(id)?.title != "First question" }
        chat.writesTitles = false
        for number in 2...4 {
            XCTAssertTrue(chat.send("Question \(number)", in: id))
            try await wait("reply \(number)") { chat.activeID == nil }
        }
        let before = try await chat.countContext(of: id, draft: "typing")
        XCTAssertTrue(before.count.exact)
        XCTAssertGreaterThan(before.count.tools, 200)
        XCTAssertEqual(before.pieces.filter { $0.part == .questions }.count, 4)
        XCTAssertEqual(before.pieces.last?.part, .draft)

        try await chat.shorten(id)
        let short = try XCTUnwrap(chat.conversation(id))
        XCTAssertEqual(short.messages.count, 8, "everything stays visible")
        XCTAssertEqual(short.remembered.map(\.content).first, "Question 3")
        XCTAssertFalse(short.summary?.text.isEmpty ?? true)
        let after = try await chat.countContext(of: id, draft: "")
        XCTAssertEqual(after.pieces.filter { $0.part == .questions }.count, 2)
        for (name, view) in [
            ("context", AnyView(ContextView(chatID: id, draft: "").environmentObject(chat))),
            ("chat-short", AnyView(NavigationStack {
                ChatScreen(id: id, preparedDraft: .constant(nil)).environmentObject(chat)
            }))] {
            try await draw(view, named: name, size: CGSize(width: 402, height: 874), dark: true,
                           router: AppRouter())
        }
        let copy = try XCTUnwrap(chat.duplicate(id))
        XCTAssertEqual(chat.conversation(copy)?.messages.count, 8)
        chat.undoShorten(id)
        XCTAssertEqual(chat.conversation(id)?.remembered.count, 8)

        // Unsent text survives iOS closing the app.
        chat.drafts[id] = "half a thought"
        chat.saveDrafts()
        let again = ChatStore(connectionManager: stores.connection, fileURL: file)
        XCTAssertEqual(again.drafts[id], "half a thought")
        chat.delete(id)
        chat.delete(copy)
    }

    /// 4.2: two devices, one laptop.
    func testChatsAreTheSameOnTwoDevices() async throws {
        func device() -> ChatStore {
            let store = ChatStore(connectionManager: stores.connection,
                                  fileURL: FileManager.default.temporaryDirectory
                                    .appendingPathComponent("chats-\(UUID().uuidString).json"))
            store.writesTitles = false
            return store
        }
        let phone = device(), tablet = device()
        let id = phone.newChat()
        XCTAssertTrue(phone.send("Hello from the phone", in: id))
        try await wait("reply") { phone.activeID == nil }
        await phone.sync()
        await tablet.sync()
        XCTAssertEqual(tablet.conversation(id)?.messages.map(\.content),
                       phone.conversation(id)?.messages.map(\.content), tablet.syncNote ?? "")
        XCTAssertEqual(tablet.conversation(id)?.messages.count, 2)

        tablet.rename(id, to: "Renamed")
        await tablet.sync()
        await phone.sync()
        XCTAssertEqual(phone.conversation(id)?.title, "Renamed")

        // Both change it before either has seen the other's change.
        XCTAssertTrue(tablet.send("Second question", in: id))
        try await wait("second reply") { tablet.activeID == nil }
        phone.togglePin(id)
        await tablet.sync()
        await phone.sync()
        await tablet.sync()
        for store in [phone, tablet] {
            XCTAssertEqual(store.conversation(id)?.messages.count, 4, store.syncNote ?? "")
            XCTAssertEqual(store.conversation(id)?.pinned, true)
        }

        // Several at once: this froze the app when one woke up too early.
        for _ in 0..<5 {
            let many = (0..<6).map { _ in Task { await phone.sync() } }
            for one in many { await one.value }
        }

        phone.delete(id)
        await phone.sync()
        await tablet.sync()
        XCTAssertNil(tablet.conversation(id))
        await tablet.sync()
        await phone.sync()
        XCTAssertNil(phone.conversation(id))
    }

    func testSettingsAreTheSameOnTwoDevices() async throws {
        func device() throws -> (SettingsStore, ChatStore, SettingsSync) {
            let defaults = try XCTUnwrap(UserDefaults(suiteName: "device-\(UUID().uuidString)"))
            let settings = SettingsStore(defaults: defaults)
            let chat = ChatStore(connectionManager: stores.connection, defaults: defaults,
                                 fileURL: FileManager.default.temporaryDirectory
                                    .appendingPathComponent("chats-\(UUID().uuidString).json"))
            return (settings, chat, SettingsSync(settings: settings, chat: chat,
                                                 connection: stores.connection, defaults: defaults))
        }
        let (phone, phoneChat, phoneSync) = try device()
        let (tablet, tabletChat, tabletSync) = try device()
        phone.accentPreset = .moss
        phone.pinnedCommands = ["a", "b"]
        phoneChat.systemPrompt = "Answer in German"
        phoneChat.maxTokens = 4096
        phoneChat.thinking = .low
        await phoneSync.sync()
        await tabletSync.sync()
        XCTAssertEqual(tablet.accentPreset, .moss)
        XCTAssertEqual(tablet.pinnedCommands, ["a", "b"])
        XCTAssertEqual(tabletChat.systemPrompt, "Answer in German")
        XCTAssertEqual(tabletChat.maxTokens, 4096)
        XCTAssertEqual(tabletChat.thinking, .low)
        tabletChat.thinking = .high
        await tabletSync.sync()
        await phoneSync.sync()
        XCTAssertEqual(phoneChat.thinking, .high)
        XCTAssertEqual(phone.accentPreset, .moss)
        phone.accentPreset = .ember
        await phoneSync.sync()
    }

    /// 4.2: a reply of about 29,000 tokens took seconds to open.
    func testLongReplyOpensQuickly() async throws {
        let part = "## Part\n\nSome **bold** text with `code` and a [link](https://example.com), "
            + String(repeating: "and a few more words ", count: 12)
            + "\n\n- one\n- two\n\n```swift\n"
            + String(repeating: "let value = compute(\"text\", 42) // note\n", count: 12) + "```\n\n"
        let text = String(repeating: part, count: 120)
        XCTAssertGreaterThan(text.count, 100_000)
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("chats-\(UUID().uuidString).json")
        let saved = Conversation(title: "Long", messages: [
            ChatMessage(role: .user, content: "Write a lot"),
            ChatMessage(role: .assistant, content: text, reasoning: text)])
        try BridgeJSON.encoder.encode([saved]).write(to: file)
        let chat = ChatStore(connectionManager: stores.connection, fileURL: file)
        let size = CGSize(width: 402, height: 874)

        func open(_ view: some View) throws -> (seconds: Double, window: UIWindow) {
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: size)
            let start = Date()
            window.rootViewController = UIHostingController(rootView: view
                .environmentObject(chat).nexStores(stores).environmentObject(AppRouter()))
            window.makeKeyAndVisible()
            window.layoutIfNeeded()
            return (Date().timeIntervalSince(start), window)
        }
        let (new, window) = try open(NavigationStack {
            ChatScreen(id: saved.id, preparedDraft: .constant(nil))
        })
        let start = Date()
        while ReplyCache.needsPreparing(saved.messages[1]) {
            XCTAssertLessThan(Date().timeIntervalSince(start), 20)
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let ready = Date().timeIntervalSince(start)
        try await Task.sleep(nanoseconds: 1_500_000_000)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let folder = URL(fileURLWithPath: "/tmp/nex-shots")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? image.pngData()?.write(to: folder.appendingPathComponent("chat-long.png"))
        window.isHidden = true
        window.rootViewController = nil
        // How 4.1 did it: the whole reply as one view.
        let (old, oldWindow) = try open(ScrollView {
            MarkdownView(blocks: MarkdownParser.parse(text))
        })
        oldWindow.isHidden = true
        oldWindow.rootViewController = nil
        print("LONG CHAT: error: none, frozen \(new) s, ready after \(ready) s, 4.1 frozen \(old) s")
        XCTAssertLessThan(new, old / 2)
    }

    @discardableResult
    private func draw(_ view: AnyView, named name: String, size: CGSize, dark: Bool,
                      router: AppRouter, until ready: (() -> Bool)? = nil) async throws -> UIImage {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.overrideUserInterfaceStyle = dark ? .dark : .light
        let host = UIHostingController(rootView: view
            .nexStores(stores)
            .environmentObject(router)
            .tint(Theme.accent)
            .environment(\.horizontalSizeClass, size.width > 700 ? .regular : .compact))
        window.rootViewController = host
        window.makeKeyAndVisible()
        if let ready { try await wait(name, seconds: 40, until: ready) }
        try await Task.sleep(nanoseconds: 1_200_000_000)
        window.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        // The simulator shares /tmp with the Mac; build.yml uploads these.
        let folder = URL(fileURLWithPath: "/tmp/nex-shots")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? image.pngData()?.write(to: folder.appendingPathComponent("\(name).png"))
        window.isHidden = true
        window.rootViewController = nil
        return image
    }
}
