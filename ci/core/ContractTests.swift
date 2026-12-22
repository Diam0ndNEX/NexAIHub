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
        _ = try answer(SharedSettings.self, "app-settings")
        _ = try answer(ChatSyncResponse.self, "chats")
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
