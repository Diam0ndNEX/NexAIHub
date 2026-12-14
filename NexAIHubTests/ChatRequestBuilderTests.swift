import XCTest
@testable import NexAIHub

final class ChatRequestBuilderTests: XCTestCase {
    private func textAttachment(_ name: String, _ text: String) -> Attachment {
        Attachment(id: UUID(), kind: .text, name: name, text: text, imageFile: nil)
    }

    private func imageAttachment(file: String = "p.jpg") -> Attachment {
        Attachment(id: UUID(), kind: .image, name: "Photo 1", text: nil,
                   imageFile: file)
    }

    func testPlainTextStaysPlainString() {
        let message = ChatMessage(role: .user, content: "Hello")
        let content = ChatRequestBuilder.content(for: message) { _ in nil }
        guard case .text(let string)? = content else {
            return XCTFail("expected .text, got \(String(describing: content))")
        }
        XCTAssertEqual(string, "Hello")
    }

    func testTextAttachmentBecomesFencedBlock() {
        let message = ChatMessage(role: .user, content: "See:",
                                  attachments: [textAttachment("main.swift", "print(1)")])
        let content = ChatRequestBuilder.content(for: message) { _ in nil }
        guard case .text(let string)? = content else {
            return XCTFail("expected .text, got \(String(describing: content))")
        }
        XCTAssertEqual(string, "See:\n\n```main.swift\nprint(1)\n```")
    }

    func testImageBecomesDataURLPart() {
        let message = ChatMessage(role: .user, content: "",
                                  attachments: [imageAttachment()])
        let data = Data([0xFF, 0xD8, 0x01])
        let content = ChatRequestBuilder.content(for: message) { _ in data }
        guard case .parts(let parts)? = content else {
            return XCTFail("expected .parts, got \(String(describing: content))")
        }
        XCTAssertEqual(parts.count, 1)
        XCTAssertEqual(parts.first?.type, .imageURL)
        XCTAssertEqual(parts.first?.imageURL?.url,
                       "data:image/jpeg;base64,\(data.base64EncodedString())")
    }

    func testImageWithoutDataIsSkipped() {
        let message = ChatMessage(role: .user, content: "What is this?",
                                  attachments: [imageAttachment()])
        let content = ChatRequestBuilder.content(for: message) { _ in nil }
        guard case .text(let string)? = content else {
            return XCTFail("expected .text, got \(String(describing: content))")
        }
        XCTAssertEqual(string, "What is this?")
    }

    func testMixedTextAndImageProducesParts() {
        let message = ChatMessage(role: .user, content: "Describe",
                                  attachments: [imageAttachment()])
        let content = ChatRequestBuilder.content(for: message) { _ in Data([1, 2, 3]) }
        guard case .parts(let parts)? = content else {
            return XCTFail("expected .parts, got \(String(describing: content))")
        }
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts.first?.type, .text)
        XCTAssertEqual(parts.first?.text, "Describe")
        XCTAssertEqual(parts.last?.type, .imageURL)
    }

    func testEmptyMessageWithoutAttachmentsReturnsNil() {
        let message = ChatMessage(role: .user, content: "   ")
        XCTAssertNil(ChatRequestBuilder.content(for: message) { _ in nil })
    }
}