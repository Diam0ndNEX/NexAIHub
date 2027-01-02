import XCTest
@testable import NexAIHub

final class AnswerStoreTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("answers-\(UUID().uuidString)")
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    func testKeepsAndFindsAgain() {
        let store = AnswerStore(folder: folder)
        XCTAssertNil(store.lastTime(of: "a"))
        store.keep(Data("1".utf8), laptop: "a", path: "/v1/services")
        store.keep(Data("2".utf8), laptop: "a", path: "/v1/services")
        store.keep(Data("3".utf8), laptop: "b", path: "/v1/services")
        store.keep(Data("4".utf8), laptop: "a", path: "/v1/inside/battery?days=7&fresh=1")
        XCTAssertEqual(store.find(laptop: "a", path: "/v1/services"), Data("2".utf8))
        store.flush()
        // After a restart of the app.
        let again = AnswerStore(folder: folder)
        XCTAssertEqual(again.find(laptop: "a", path: "/v1/services"), Data("2".utf8))
        XCTAssertEqual(again.find(laptop: "b", path: "/v1/services"), Data("3".utf8))
        XCTAssertEqual(again.find(laptop: "a", path: "/v1/inside/battery?days=7"), Data("4".utf8))
        XCTAssertNil(again.find(laptop: "a", path: "/v1/inside/battery?days=30"))
        XCTAssertNotNil(again.lastTime(of: "a"))
        again.forget(laptop: "a")
        again.flush()
        XCTAssertNil(again.find(laptop: "a", path: "/v1/services"))
        XCTAssertNotNil(again.find(laptop: "b", path: "/v1/services"))
    }

    func testPrivateThingsAreNeverKept() {
        for path in ["/v1/clipboard", "/v1/files/text?path=a", "/v1/files/content?path=a", "/v1/security/devices", "/v1/ntfy", "/v1/backup/export",
                     "/v1/access", "/v1/chat/jobs", "/v1/terminals", "/v1/terminals/history", "/v1/engines/run", "/v1/system/stream", "/v1/statusx"] {
            XCTAssertFalse(AnswerStore.keeps(path), path)
        }
        for path in ["/v1/status", "/v1/system/history?seconds=60", "/v1/files/list?path=C%3A", "/v1/services/basalt/log?lines=300", "/v1/projects?fresh=1"] {
            XCTAssertTrue(AnswerStore.keeps(path), path)
        }
    }
}
