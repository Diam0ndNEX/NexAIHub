import XCTest
@testable import NexAIHub

final class ChatExporterTests: XCTestCase {
    func testMarkdownStructure() {
        var conversation = Conversation(title: "My Chat")
        conversation.messages = [
            ChatMessage(role: .user, content: "hello"),
            ChatMessage(role: .assistant, content: "hi there", reasoning: "um")
        ]
        let markdown = ChatExporter.markdown(for: conversation)
        XCTAssertTrue(markdown.contains("# My Chat"))
        XCTAssertTrue(markdown.contains("## You"))
        XCTAssertTrue(markdown.contains("hello"))
        XCTAssertTrue(markdown.contains("## Nex"))
        XCTAssertTrue(markdown.contains("hi there"))
        XCTAssertTrue(markdown.contains("> **Thinking:** um"))
    }

    func testStreamingMessagesSkipped() {
        var conversation = Conversation(title: "T")
        conversation.messages = [
            ChatMessage(role: .user, content: "q"),
            ChatMessage(role: .assistant, content: "partial", state: .streaming)
        ]
        let markdown = ChatExporter.markdown(for: conversation)
        XCTAssertTrue(markdown.contains("q"))
        XCTAssertFalse(markdown.contains("partial"))
    }

    func testAttachmentsInExport() {
        var conversation = Conversation(title: "T")
        conversation.messages = [
            ChatMessage(role: .user, content: "see",
                        attachments: [
                            Attachment(id: UUID(), kind: .text, name: "a.swift",
                                       text: "let x = 1"),
                            Attachment(id: UUID(), kind: .image, name: "p.jpg",
                                       text: nil, imageFile: "p.jpg")
                        ])
        ]
        let markdown = ChatExporter.markdown(for: conversation)
        XCTAssertTrue(markdown.contains("```a.swift"))
        XCTAssertTrue(markdown.contains("let x = 1"))
        XCTAssertTrue(markdown.contains("*[image: p.jpg]*"))
    }

    func testShareFileName() {
        XCTAssertEqual(ChatExporter.shareFileName(for: "My Chat!"), "My-Chat.md")
        XCTAssertEqual(ChatExporter.shareFileName(for: ""), "chat.md")
        XCTAssertEqual(ChatExporter.shareFileName(for: "a/b\\c:d"), "a-b-c-d.md")
        let long = String(repeating: "x", count: 100)
        let name = ChatExporter.shareFileName(for: long)
        XCTAssertEqual(name.count, 63) // 60 chars + ".md"
        XCTAssertTrue(name.hasSuffix(".md"))
    }
}