import XCTest
import SwiftUI
@testable import NexAIHub

/// 4.0 pure logic.
@MainActor
final class V4Tests: XCTestCase {

    // MARK: Wire format

    func testTerminalJobDecodes() throws {
        // 3.0 named this jobID, so the terminal never worked.
        let run = try BridgeJSON.decoder.decode(
            TerminalRunResponse.self, from: Data(#"{"job_id":"ab12","state":"running"}"#.utf8))
        XCTAssertEqual(run.jobId, "ab12")
    }

    func testFractionalTimingsDecode() {
        let event = SSEEvent(event: "done", data: #"{"state":"done","finish_reason":"stop","stats":{"prompt_tokens":12,"completion_tokens":40,"ttft_ms":812.3,"tokens_per_s":61.5,"total_ms":1650.9,"tokens_estimated":false}}"#)
        guard case .done(let payload)? = BridgeClient.mapStreamEvent(event) else {
            return XCTFail("the done event was dropped")
        }
        XCTAssertEqual(payload.stats?.ttftMs, 812.3)
    }

    func testClearedFolderIsSent() throws {
        let body = try BridgeJSON.encoder.encode(CommandUpdateRequest(name: "a", cwd: ""))
        XCTAssertTrue(String(decoding: body, as: UTF8.self).contains(#""cwd":"""#))
    }

    // MARK: 4.1

    func testThinkingLevels() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "thinking-\(UUID().uuidString)"))
        XCTAssertEqual(ThinkingLevel.saved(in: defaults), .off)
        defaults.set(true, forKey: "chat.thinking")
        XCTAssertEqual(ThinkingLevel.saved(in: defaults), .high)
        defaults.set("low", forKey: "chat.thinkingLevel")
        XCTAssertEqual(ThinkingLevel.saved(in: defaults), .low)
        XCTAssertEqual(ThinkingLevel.off.templateArguments, ["enable_thinking": .bool(false)])
        var params = GenerationParams()
        params.chatTemplateKwargs = ThinkingLevel.xhigh.templateArguments
        let body = String(decoding: try BridgeJSON.encoder.encode(params), as: UTF8.self)
        XCTAssertTrue(body.contains(#""reasoning_effort":"xhigh""#), body)
    }

    func testCPUPowerDecodes() throws {
        let sample = try BridgeJSON.decoder.decode(
            SystemSample.self, from: Data(#"{"t":1.0,"cpu_pct":12.0,"cpu_power_w":20.1}"#.utf8))
        XCTAssertEqual(StatsChartSeries.cpuPower.value(for: sample), 20.1)
        let old = try BridgeJSON.decoder.decode(SystemSample.self, from: Data(#"{"t":1.0}"#.utf8))
        XCTAssertNil(old.cpuPowerW)
    }

    // MARK: 4.3.1

    /// The Core tests (ci/core) check names and formats; this checks that a
    /// block with a save button really draws.
    func testSaveButtonDraws() throws {
        let view = CodeBlockView(language: "html countdown.html", code: "<h1>Hi</h1>")
        let host = UIHostingController(rootView: view.frame(width: 360))
        XCTAssertGreaterThan(host.sizeThatFits(in: CGSize(width: 360, height: 2000)).height, 90)
        XCTAssertTrue(ChatStore.codeOnlyGuide.hasSuffix("countdown.html\n\n"))
    }

    // MARK: 4.3

    func testStepsKeepTheirPlace() throws {
        var message = ChatMessage(role: .assistant, content: "Grüß dich.", state: .streaming)
        let json = #"{"i":1,"c":"","r":"","e":{"id":"a","kind":"tool","state":"running","title":"Writing x.html","detail":""}}"#
        let delta = try BridgeJSON.decoder.decode(JobDelta.self, from: Data(json.utf8))
        message.apply(try XCTUnwrap(delta.e))
        message.content += " Done."
        message.apply(ChatStep(id: "a", kind: "file", state: "done", title: "x.html",
                               path: "x.html", size: 5))
        XCTAssertEqual(message.steps?.count, 1)
        XCTAssertEqual(message.steps?.first?.at, "Grüß dich.".utf8.count)
        let rows = ChatRow.rows(for: [message], openThoughts: [])
        XCTAssertEqual(rows.map { row -> String in
            switch row.kind {
            case .block: "text"
            case .step(let step): step.title
            case .footer: "footer"
            default: "?"
            }
        }, ["text", "x.html", "text", "footer"])

        // A new version replaces the card; what still ran is closed.
        message.apply(ChatStep(id: "b", kind: "file", state: "done", title: "x.html", path: "x.html"))
        message.apply(ChatStep(id: "c", kind: "tool", state: "waiting", title: "Script", code: "1"))
        message.closeSteps()
        XCTAssertEqual(message.steps?.map(\.id), ["b", "c"])
        XCTAssertEqual(message.steps?.last?.state, "stopped")
        let copy = try BridgeJSON.decoder.decode(ChatMessage.self,
                                                 from: BridgeJSON.encoder.encode(message))
        XCTAssertEqual(copy.steps, message.steps)
    }

    func testAppComesBackAsItWas() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "back-\(UUID().uuidString)"))
        let first = ConnectionManager(defaults: defaults)
        first.addConnection(name: "Laptop", endpoints: [Endpoint(kind: .lan, host: "10.0.0.10", port: 8765)],
                            token: "t")
        XCTAssertFalse(ConnectionManager(defaults: defaults).linkState.isConnected,
                       "it never answered, so nothing may be assumed")

        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        LastSeen(sample: SystemSample(t: 5, cpuPct: 12),
                 usage: [UsageDay(day: "2026-12-22", requests: 1, promptTokens: 2, outputTokens: 3,
                                  gpuWh: 4)]).write(to: file)
        let seen = try XCTUnwrap(LastSeen.read(from: file))
        XCTAssertEqual(seen.sample?.cpuPct, 12)
        XCTAssertEqual(seen.usage.first?.gpuWh, 4)
        LastSeen(saved: Date(timeIntervalSinceNow: -2 * LastSeen.maxAge)).write(to: file)
        XCTAssertNil(LastSeen.read(from: file))
    }

    func testReadAloudSkipsCode() {
        XCTAssertEqual(ReadAloud.plain("# Hi\n\n**You** and `me`\n\n```swift\nlet a = 1\n```\n- one"),
                       "Hi\nYou and me\none")
    }

    func testPathsAreEscaped() {
        XCTAssertEqual(BridgeClient.escape("a b&c=ü+#.txt"), "a%20b%26c%3D%C3%BC%2B%23.txt")
    }

    /// 4.2 shrank the whole chat on a long press. Words must be selectable.
    func testTextCanBeSelected() {
        let view = UITextView(usingTextLayoutManager: false)
        view.attributedText = NativeText.inline(InlineParser.parse("Some **bold** [link](https://a.b)"),
                                                size: 16)
        XCTAssertEqual(view.text, "Some bold link")
        let list = NativeText.list(ordered: true, items: [
            MDListItem(indent: 0, inline: [.text("a")]), MDListItem(indent: 1, inline: [.text("b")])],
                                   size: 16)
        XCTAssertEqual(list.string, "1.\ta\n2.\tb")
    }

    // MARK: 4.2

    func testMergeKeepsEveryMessage() {
        let first = ChatMessage(role: .user, content: "1", createdAt: Date(timeIntervalSince1970: 1))
        let second = ChatMessage(role: .assistant, content: "2", createdAt: Date(timeIntervalSince1970: 2))
        let third = ChatMessage(role: .user, content: "3", createdAt: Date(timeIntervalSince1970: 3))
        let id = UUID()
        let one = Conversation(id: id, title: "Old", updatedAt: Date(timeIntervalSince1970: 10),
                               messages: [first, second])
        let two = Conversation(id: id, title: "New", updatedAt: Date(timeIntervalSince1970: 20),
                               messages: [first, third])
        for merged in [ChatMerge.merge(one, two), ChatMerge.merge(two, one)] {
            XCTAssertEqual(merged.messages.map(\.content), ["1", "2", "3"])
            XCTAssertEqual(merged.title, "New")
        }
    }

    func testFaceIDIsAllowedToBeUsed() {
        // The key was missing up to 4.1, so iOS always asked for the passcode.
        XCTAssertNotNil(Bundle.main.object(forInfoDictionaryKey: "NSFaceIDUsageDescription"))
    }

    func testLongThoughtsAreSplitWithoutLosingText() {
        let text = (0..<500).map { "Line \($0) of the thoughts" }.joined(separator: "\n")
        let pieces = PreparedReply.pieces(of: text)
        XCTAssertGreaterThan(pieces.count, 5)
        XCTAssertEqual(pieces.joined(separator: "\n"), text)
        let reply = PreparedReply.make(content: "<think>a</think>\n# Hi", reasoning: nil)
        XCTAssertEqual(reply.thoughts, ["a"])
        XCTAssertEqual(reply.content, "# Hi")
    }

    // MARK: Pairing

    func testInviteKeepsHttps() throws {
        let invite = DeviceInvite(name: "My Legion", token: "to+ken/=", endpoints: [
            Endpoint(kind: .custom, host: "legion.ts.net", port: 8443, scheme: "https"),
            Endpoint(kind: .lan, host: "10.0.0.10", port: 8765)])
        let url = try XCTUnwrap(invite.url)
        let read = try XCTUnwrap(DeviceInvite(url: url))
        XCTAssertEqual(read.name, "My Legion")
        XCTAssertEqual(read.token, "to+ken/=")
        XCTAssertEqual(read.endpoints.map(\.scheme), ["https", nil])
        XCTAssertEqual(read.endpoints.map(\.port), [8443, 8765])
    }

    // MARK: Terminal

    func testTerminalCleansOutput() {
        XCTAssertEqual(TerminalText.clean("\u{1B}[32mok\u{1B}[0m\r\n10%\r50%\r100%\nend"),
                       "ok\n100%\nend")
    }

    func testCommandForCmd() {
        XCTAssertEqual(CommandText.forCmd("echo \"hi\""),
                       "powershell -NoProfile -Command \"echo \\\"hi\\\"\"")
    }

    // MARK: Chat

    func testRequestMessages() {
        let file = Attachment(id: UUID(), kind: .text, name: "a.txt", text: "body")
        let messages = [
            ChatMessage(role: .user, content: "Read this", attachments: [file]),
            ChatMessage(role: .assistant, content: "", state: .error("x")),
            ChatMessage(role: .assistant, content: "part", state: .streaming)]
        let wire = ChatStore.requestMessages(messages, systemPrompt: " Be brief ")
        XCTAssertEqual(wire.map(\.role), ["system", "user"])
        guard case .text(let text) = wire[1].content else { return XCTFail("expected text") }
        XCTAssertTrue(text.contains("Read this") && text.contains("a.txt") && text.contains("body"))
    }

    func testChatTitle() {
        XCTAssertEqual(ChatStore.title(for: "First line\nsecond"), "First line")
        XCTAssertEqual(ChatStore.title(for: String(repeating: "a", count: 80)).count, 49)
    }

    func testUpdateJobProgress() throws {
        let json = #"{"checking":false,"checked_at":1.5,"components":[],"job":{"running":true,"restarting":false,"ids":["basalt"],"steps":[{"id":"a","component":"basalt","title":"Download","state":"done","message":"","progress":null},{"id":"b","component":"basalt","title":"Unpack","state":"working","message":"","progress":0.5},{"id":"c","component":"basalt","title":"Start","state":"pending","message":"","progress":null}],"can_cancel":true,"started":1.0,"finished":null,"ok":null,"message":""}}"#
        let state = try BridgeJSON.decoder.decode(UpdatesState.self, from: Data(json.utf8))
        XCTAssertEqual(state.job?.progress ?? 0, 0.5, accuracy: 0.001)
        XCTAssertEqual(state.job?.currentStep?.title, "Unpack")
        XCTAssertEqual(state.job?.canCancel, true)
    }

    // MARK: Text

    func testScheduleText() {
        var schedule = ScheduleInfo(id: "1", commandId: "c", mode: "interval", enabled: false)
        schedule.everyMinutes = 120
        XCTAssertEqual(ScheduleText.describe(schedule), "Every 2 hours")
        schedule.everyMinutes = 45
        XCTAssertEqual(ScheduleText.describe(schedule), "Every 45 minutes")
        schedule.mode = "daily"
        schedule.at = "03:00"
        XCTAssertEqual(ScheduleText.describe(schedule), "Every day at 03:00")
    }

    func testClockTimeRoundTrip() {
        for text in ["00:05", "09:30", "23:59"] {
            XCTAssertEqual(ClockTime.text(ClockTime.date(text)), text)
        }
    }

    func testPaletteMatching() {
        XCTAssertTrue(CommandPalette.matches("gate rest", title: "Hermes gateway", keywords: "restart stop"))
        XCTAssertFalse(CommandPalette.matches("gate chat", title: "Hermes gateway", keywords: "restart"))
    }

    func testChangelogJoinsWrappedLines() {
        let entries = Changelog.parse("## 4.0.0 - 2026-12-22\n\nIntro.\n\n- One\n  goes on\n- Two")
        XCTAssertEqual(entries.first?.lines, ["Intro.", "One goes on", "Two"])
    }

    /// Text on the accent colours has to be readable in both modes.
    func testAccentContrast() {
        func luminance(_ color: UIColor) -> Double {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            color.getRed(&r, green: &g, blue: &b, alpha: &a)
            func linear(_ v: CGFloat) -> Double {
                let v = Double(v)
                return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
        }
        func contrast(_ one: Color, _ two: Color, _ style: UIUserInterfaceStyle) -> Double {
            let traits = UITraitCollection(userInterfaceStyle: style)
            let values = [one, two].map { luminance(UIColor($0).resolvedColor(with: traits)) }
            return ((values.max() ?? 0) + 0.05) / ((values.min() ?? 0) + 0.05)
        }
        for style in [UIUserInterfaceStyle.dark, .light] {
            for preset in AccentPreset.allCases {
                XCTAssertGreaterThan(contrast(preset.color, Theme.onAccent, style), 4.5, preset.label)
                XCTAssertGreaterThan(contrast(preset.color, Theme.surface, style), 4.5, preset.label)
            }
            for color in [Theme.success, Theme.warning, Theme.danger] {
                XCTAssertGreaterThan(contrast(color, Theme.surface, style), 4.5)
            }
        }
    }

    func testNumbersAsATable() {
        let text = ExportedTable.text([SystemSample(t: 0, cpuPct: 12.5), SystemSample(t: 60, cpuPct: nil)])
        XCTAssertEqual(text, "Time,CPU\n1970-01-01T00:00:00Z,12.50\n1970-01-01T00:01:00Z,\n")
        XCTAssertNil(ExportedTable([]))
    }
    func testTerminalNames() throws {
        let json = #"{"id":"a","name":"","color":"","shell":"pwsh","shell_name":"PowerShell 7","title":"","cwd":"C:\\Users\\me","running":true,"exit_code":null,"created":1,"last_output":1,"cols":80,"rows":24,"end":5,"busy":false,"marks":true,"command":null,"command_s":null,"last_command":{"command":"dir","exit_code":0,"seconds":0.1},"commands":1,"progress":null,"bells":0,"notify":true,"watching":0,"pid":4}"#
        var info = try BridgeJSON.decoder.decode(TerminalInfo.self, from: Data(json.utf8))
        XCTAssertEqual(info.label, "me")
        info.busy = true
        info.command = "git push origin"
        XCTAssertEqual(info.label, "git")
        info.name = "Mine"
        XCTAssertEqual(info.label, "Mine")
    }
}
