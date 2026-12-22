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

    func testTerminalFolderSticks() {
        let wrapped = TerminalText.wrap("cd src", cwd: "C:\\it's here")
        XCTAssertTrue(wrapped.hasPrefix("Set-Location -LiteralPath 'C:\\it''s here'\ncd src\n"))
        let split = TerminalText.split("a.txt\r\n\(TerminalText.marker)C:\\src\r\n")
        XCTAssertEqual(split.text, "a.txt\r\n")
        XCTAssertEqual(split.cwd, "C:\\src")
        XCTAssertNil(TerminalText.split("no marker").cwd)
    }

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
}
