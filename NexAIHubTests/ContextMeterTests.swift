import XCTest
@testable import NexAIHub

final class ContextMeterTests: XCTestCase {
    func testEstimateIsCharsOverFour() {
        let messages = [ChatMessage(role: .user,
                                    content: String(repeating: "a", count: 40))]
        XCTAssertEqual(ContextMeter.estimate(messages: messages, systemPrompt: nil), 10)
    }

    func testEstimateIsZeroWhenEmpty() {
        XCTAssertEqual(ContextMeter.estimate(messages: [], systemPrompt: nil), 0)
    }

    func testEstimateIncludesSystemPromptImagesAndTextAttachments() {
        var message = ChatMessage(role: .user,
                                  content: String(repeating: "c", count: 40))
        message.attachments = [
            Attachment(id: UUID(), kind: .image, name: "p.jpg",
                       text: nil, imageFile: "p.jpg"),
            Attachment(id: UUID(), kind: .text, name: "note.txt",
                       text: String(repeating: "d", count: 40), imageFile: nil),
        ]
        // 100 (system) + 10 (message) + 64 (image) + 10 (text attachment).
        let system = String(repeating: "b", count: 400)
        XCTAssertEqual(ContextMeter.estimate(messages: [message], systemPrompt: system), 184)
    }

    func testContextLimitPrefersLoadedContext() {
        let models = [
            ModelInfo(key: "a", name: "A", maxContext: 8192,
                      loaded: true, loadedContext: 32768),
            ModelInfo(key: "b", name: "B", maxContext: 4096,
                      loaded: false, loadedContext: nil),
        ]
        XCTAssertEqual(ContextMeter.contextLimit(models: models, modelKey: "a"), 32768)
        XCTAssertEqual(ContextMeter.contextLimit(models: models, modelKey: "b"), 4096)
        XCTAssertNil(ContextMeter.contextLimit(models: models, modelKey: "zzz"))
        XCTAssertNil(ContextMeter.contextLimit(models: models, modelKey: nil))
    }

    func testContextLimitFallsBackToMaxContext() {
        let models = [ModelInfo(key: "a", name: "A", maxContext: 8192,
                                loaded: true, loadedContext: nil)]
        XCTAssertEqual(ContextMeter.contextLimit(models: models, modelKey: "a"), 8192)
    }

    func testFractionAndThreshold() {
        XCTAssertNil(ContextMeter.fraction(estimated: 10, limit: 0))
        XCTAssertNil(ContextMeter.fraction(estimated: 10, limit: nil))
        XCTAssertEqual(ContextMeter.fraction(estimated: 85, limit: 100) ?? -1,
                       0.85, accuracy: 0.0001)
        XCTAssertTrue(ContextMeter.overThreshold(0.85))
        XCTAssertFalse(ContextMeter.overThreshold(0.84))
        XCTAssertFalse(ContextMeter.overThreshold(nil))
    }

    func testTrimmedDropsOldestButKeepsLastExchange() {
        var messages: [ChatMessage] = []
        for i in 0..<10 {
            messages.append(ChatMessage(
                role: .user, content: String(repeating: "u", count: 40 * (i + 1))))
            messages.append(ChatMessage(
                role: .assistant, content: String(repeating: "a", count: 40)))
        }
        let conversation = Conversation(messages: messages)
        // Limit 500 -> threshold 425 tokens; the full transcript is ~5600.
        let trimmed = ContextMeter.trimmed(conversation: conversation, limit: 500)
        XCTAssertGreaterThanOrEqual(trimmed.count, 2)
        XCTAssertLessThan(trimmed.count, messages.count)
        XCTAssertEqual(trimmed.first?.role, .user)
        XCTAssertEqual(trimmed.last?.role, .assistant)
        XCTAssertLessThanOrEqual(
            ContextMeter.estimate(messages: trimmed, systemPrompt: nil), 425)
    }

    func testTrimmedNeverDropsBelowTheLastExchange() {
        var messages: [ChatMessage] = []
        for _ in 0..<5 {
            messages.append(ChatMessage(role: .user,
                                        content: String(repeating: "u", count: 400)))
            messages.append(ChatMessage(role: .assistant,
                                        content: String(repeating: "a", count: 400)))
        }
        let conversation = Conversation(messages: messages)
        // Threshold 42 tokens is below even the last exchange -> it all stays.
        let trimmed = ContextMeter.trimmed(conversation: conversation, limit: 50)
        XCTAssertEqual(trimmed.count, 2)
        XCTAssertEqual(trimmed.first?.role, .user)
        XCTAssertEqual(trimmed.last?.role, .assistant)
    }

    func testTrimmedKeepsEverythingUnderThreshold() {
        let messages = [ChatMessage(role: .user, content: "hello")]
        let conversation = Conversation(messages: messages)
        XCTAssertEqual(ContextMeter.trimmed(conversation: conversation, limit: 1000),
                       messages)
    }
}