import Foundation
import XCTest
@testable import NexAIHub

/// Runs on Linux, without a simulator: does the app understand every answer
/// of the real bridge? `ci/core/run.sh` starts one and saves its answers.
final class ContractTests: XCTestCase {
    private func answer<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
        let folder = try XCTUnwrap(ProcessInfo.processInfo.environment["NEX_ANSWERS"])
        let data = try Data(contentsOf: URL(fileURLWithPath: folder).appendingPathComponent(name + ".json"))
        do {
            return try BridgeJSON.decoder.decode(T.self, from: data)
        } catch {
            XCTFail("\(name): \(error)\n\(String(decoding: data.prefix(600), as: UTF8.self))")
            throw error
        }
    }

    func testEveryAnswerDecodes() throws {
        XCTAssertEqual(try answer(PingInfo.self, "ping").app, "nex-bridge")
        _ = try answer(StatusInfo.self, "status")
        _ = try answer(SystemSample.self, "system")
        _ = try answer(SystemHistoryResponse.self, "system-history")
        XCTAssertEqual(try answer(StackState.self, "stack").running, false)
        _ = try answer(TimelineResponse.self, "timeline")
        XCTAssertEqual(try answer(UsageResponse.self, "usage").days.count, 14)
        XCTAssertFalse(try answer(CheckupResponse.self, "checkup").checks.isEmpty)
        _ = try answer(UpdatesState.self, "updates")
        _ = try answer(KeepAwakeState.self, "keepawake")
        _ = try answer(JobListResponse.self, "jobs")
        _ = try answer(LaptopFolders.self, "laptop-files")
        XCTAssertEqual(try answer(ChatFilesResponse.self, "chat-files").files.map(\.path), ["page.html"])
        let terminals = try answer(TerminalList.self, "terminals")
        XCTAssertFalse(terminals.shells.isEmpty)
        XCTAssertTrue(try answer(TerminalReply.self, "terminal-new").terminal.running)
        _ = try answer(SharedSettings.self, "app-settings")
        _ = try answer(ChatSyncResponse.self, "chats")
        XCTAssertEqual(try answer(ChatCountResponse.self, "count").counts, [1])
        XCTAssertNotNil(try answer(SystemSample.self, "system").model, "what the model does")
        XCTAssertTrue(try answer(LaptopAccess.self, "access").home.on)
        let engines = try answer(EnginesInfo.self, "engines")
        let basalt = try XCTUnwrap(engines.engines.first)
        XCTAssertEqual(basalt.model?.name, "Qwen4 35B")
        XCTAssertEqual(basalt.settings.first { $0.key == "max-context" }?.shown, "64K")
        XCTAssertEqual(basalt.settings.first { $0.key == "lazy" }?.shown, "On")
        XCTAssertEqual(engines.presets.list.map(\.id), ["everyday", "fast", "long", "save"])
    }

    /// A whole reply with a file, as it came over the wire.
    func testReplyWithAFile() throws {
        let folder = try XCTUnwrap(ProcessInfo.processInfo.environment["NEX_ANSWERS"])
        let text = try String(contentsOfFile: folder + "/reply.txt", encoding: .utf8)
        var parser = SSEParser()
        var message = ChatMessage(role: .assistant, content: "", state: .streaming)
        var done: JobDonePayload?
        func take(_ event: SSEEvent) throws {
            let data = Data(event.data.utf8)
            if event.event == "delta" {
                let delta = try BridgeJSON.decoder.decode(JobDelta.self, from: data)
                message.content += delta.c ?? ""
                if let step = delta.e { message.apply(step) }
            } else if event.event == "done" {
                done = try BridgeJSON.decoder.decode(JobDonePayload.self, from: data)
            }
        }
        // Like URLSession's `lines`, which leaves out empty lines.
        for line in text.split(separator: "\n") {
            if let event = parser.feed(String(line)) { try take(event) }
        }
        if let event = parser.flush() { try take(event) }
        XCTAssertEqual(message.content, "On it.\n\nHere it is.")
        XCTAssertEqual(message.steps?.map(\.path), ["page.html"])
        XCTAssertEqual(done?.stats?.contextTokens, 70)
    }

    func testShorteningKeepsTheLastTwoQuestions() {
        func message(_ role: ChatMessage.Role, _ text: String) -> ChatMessage {
            ChatMessage(role: role, content: text)
        }
        var chat = Conversation(messages: [message(.user, "1"), message(.assistant, "a"),
                                           message(.user, "2"), message(.assistant, "b")])
        XCTAssertNil(chat.shortenThrough)
        chat.messages += [message(.user, "3"), message(.assistant, "c")]
        XCTAssertEqual(chat.shortenThrough, 1)
        chat.summary = ChatSummary(text: "s", through: chat.messages[1].id, at: Date())
        XCTAssertEqual(chat.remembered.map(\.content), ["2", "b", "3", "c"])
        XCTAssertEqual(chat.pieces(instructions: "i").map(\.part),
                       [.instructions, .summary, .questions, .replies, .questions, .replies])
        chat.messages.remove(at: 1)
        chat.dropLostSummary()
        XCTAssertNil(chat.summary)
        XCTAssertEqual(chat.remembered.count, 5)
    }

    func testPicturesGoWithTheQuestion() throws {
        let part = ChatContentPart(type: .imageURL, text: nil, imageURL: .init(url: "chat-file:a.jpg"))
        let message = ChatRequestMessage(role: "user", content: .parts([
            ChatContentPart(type: .text, text: "Look", imageURL: nil), part]))
        let json = String(decoding: try BridgeJSON.encoder.encode(message), as: UTF8.self)
        XCTAssertTrue(json.contains("\"image_url\":{\"url\":\"chat-file:a.jpg\"}")
                      || json.contains("\"image_url\":{\"url\":\"chat-file:a.jpg"), json)
        XCTAssertTrue(json.contains("\"type\":\"image_url\""), json)
        XCTAssertEqual(message.content.plainText, "Look")
        XCTAssertTrue(Attachment(id: UUID(), kind: .image, name: "a", path: "a.jpg").isPicture)
        XCTAssertFalse(Attachment(id: UUID(), kind: .file, name: "a", path: "a.zip").isPicture)
    }

    func testTitles() {
        XCTAssertEqual(ChatTitle.clean("**„Urlaub in Wien“**\nmore"), "Urlaub in Wien")
        XCTAssertNil(ChatTitle.clean("<think>hm</think>"))
        XCTAssertNil(ChatTitle.clean(String(repeating: "long ", count: 30)))
    }

    func testFindSeesEverything() {
        let text = MarkdownParser.parse("# A\n\n**b** `c`\n\n- d\n\n| e | f |\n|---|---|\n| g | h |\n\n```\ni\n```")
            .map(\.plainText).joined(separator: " ")
        for letter in ["A", "b", "c", "d", "e", "f", "g", "h", "i"] {
            XCTAssertTrue(text.contains(letter), letter)
        }
    }

    func testNamesOfCodeBlocks() {
        func name(_ fence: String?, _ code: String = "") -> String? { FileName.guess(fence: fence, code: code) }
        XCTAssertEqual(name("html countdown.html"), "countdown.html")
        XCTAssertEqual(name("html:src/My page.html"), "My page.html")
        XCTAssertEqual(name("title.py"), "title.py")
        XCTAssertEqual(name(#"js title="app.js""#), "app.js")
        XCTAssertNil(name("html"))
        XCTAssertNil(name("c++"))
        XCTAssertNil(name("html ../../"))
        XCTAssertEqual(name("bat", "@echo off\nREM aufräumen.bat\ndel x"), "aufräumen.bat")
        XCTAssertEqual(name("html", "<!-- index.html -->\n<p>"), "index.html")
        XCTAssertNil(name("python", "# reads data.csv and more\nimport x"))
        XCTAssertEqual(FileName.fence("html countdown.html").language, "html")
        XCTAssertEqual(MarkdownParser.parse("```html a.html\n<p>\n```"),
                       [.code(language: "html a.html", code: "<p>")])
        XCTAssertEqual(MarkdownParser.parse("```swift extra words\nx\n```"),
                       [.code(language: "swift", code: "x")])
    }

    func testScriptsAreSavedForWindows() {
        XCTAssertEqual(FileFormat.data("a\r\nb\n", name: "x.bat"), Data("a\r\nb\r\n".utf8))
        XCTAssertEqual(FileFormat.data("ü\n", name: "x.PS1"), Data([0xEF, 0xBB, 0xBF]) + Data("ü\r\n".utf8))
        XCTAssertEqual(FileFormat.data("a\n", name: "x.html"), Data("a\n".utf8))
    }

    func testChatSurvivesSaving() throws {
        var message = ChatMessage(role: .assistant, content: "Grüß dich", state: .streaming)
        message.apply(ChatStep(id: "a", kind: "tool", state: "waiting", title: "Script", code: "1"))
        message.closeSteps()
        let chat = Conversation(title: "x", messages: [message])
        let copy = try BridgeJSON.decoder.decode(Conversation.self, from: BridgeJSON.encoder.encode(chat))
        XCTAssertEqual(copy.messages.first?.steps?.first?.state, "stopped")
        XCTAssertEqual(ChatMerge.merge(chat, copy).messages.count, 1)
    }
}
