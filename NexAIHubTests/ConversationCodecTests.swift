import XCTest
@testable import NexAIHub

final class ConversationCodecTests: XCTestCase {
    func testChatMessageRoundTrip() throws {
        // Fixed whole-second date: .secondsSince1970 JSON encoding loses the
        // sub-second precision of Date(), which would break equality.
        let message = ChatMessage(role: .assistant, content: "Hello",
                                  reasoning: "think",
                                  createdAt: Date(timeIntervalSince1970: 1765693565),
                                  jobId: "j1",
                                  state: .error("boom"))
        let data = try BridgeJSON.encoder.encode(message)
        let decoded = try BridgeJSON.decoder.decode(ChatMessage.self, from: data)
        XCTAssertEqual(decoded, message)
        XCTAssertEqual(decoded.state, .error("boom"))
    }

    func testStateWireFormat() throws {
        let message = ChatMessage(role: .user, content: "hi", state: .streaming)
        let data = try BridgeJSON.encoder.encode(message)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(json?["state"] as? String, "streaming")
    }

    func testDecodeMissingOptionalFields() throws {
        let json = """
        {"id":"5A147E6D-3B3C-4A5D-8E9F-0A1B2C3D4E5F","role":"user","content":"hi",\
        "created_at":1765620000.0}
        """.data(using: .utf8)!
        let message = try BridgeJSON.decoder.decode(ChatMessage.self, from: json)
        XCTAssertEqual(message.content, "hi")
        XCTAssertEqual(message.state, .done)
        XCTAssertEqual(message.attachments, [])
        XCTAssertNil(message.jobId)
    }

    func testErrorStateWithoutMessageDecodesToUnknown() throws {
        let json = """
        {"id":"5A147E6D-3B3C-4A5D-8E9F-0A1B2C3D4E5F","role":"assistant","content":"x",\
        "created_at":1.0,"state":"error"}
        """.data(using: .utf8)!
        let message = try BridgeJSON.decoder.decode(ChatMessage.self, from: json)
        XCTAssertEqual(message.state, .error("Unknown error"))
    }

    func testConversationIdentityByID() {
        var conversation = Conversation(title: "A")
        let other = Conversation(id: conversation.id, title: "Changed")
        XCTAssertEqual(conversation, other) // same id => equal
        conversation.title = "Changed"
        XCTAssertEqual(conversation, other)
    }

    func testConversationRoundTrip() throws {
        let conversation = Conversation(title: "Test", model: "k",
                                        messages: [ChatMessage(role: .user, content: "hi")])
        let data = try BridgeJSON.encoder.encode(conversation)
        let decoded = try BridgeJSON.decoder.decode(Conversation.self, from: data)
        XCTAssertEqual(decoded.id, conversation.id)
        XCTAssertEqual(decoded.title, "Test")
        XCTAssertEqual(decoded.messages.first?.content, "hi")
        XCTAssertFalse(decoded.deleted)
    }
}