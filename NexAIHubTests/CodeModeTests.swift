import XCTest
@testable import NexAIHub

// MARK: - CodeModeTests (M16 A1)

/// Pure-logic coverage for the code mode state in FileStore: buffer
/// keys, dirty tracking, lazy tree expansion and the push/token split
/// that keeps the iPad split view from pushing full-screen.
@MainActor
final class CodeModeTests: XCTestCase {

    private func makeStore() -> FileStore {
        FileStore(connectionManager: ConnectionManager())
    }

    // MARK: Buffer keys

    func testBufferKeyJoinsRootAndPath() {
        XCTAssertEqual(FileStore.bufferKey(root: "repo", path: "a/b.swift"),
                       "repo/a/b.swift")
        // Root itself (empty path) is just the root name.
        XCTAssertEqual(FileStore.bufferKey(root: "repo", path: ""), "repo")
    }

    // MARK: Dirty tracking

    func testSetBufferMarksDirtyThenClean() {
        let store = makeStore()
        // No disk content loaded (empty fileContent): any text is dirty.
        store.setBuffer("hello", key: "k")
        XCTAssertTrue(store.isDirty("k"))
        XCTAssertEqual(store.buffers["k"], "hello")
        // Back to the baseline (empty content) clears the marker.
        store.setBuffer("", key: "k")
        XCTAssertFalse(store.isDirty("k"))
        // Untouched keys are never dirty.
        XCTAssertFalse(store.isDirty("other"))
    }

    func testMarkSavedRebasesBuffer() {
        let store = makeStore()
        store.setBuffer("typed", key: "k")
        XCTAssertTrue(store.isDirty("k"))
        store.markSaved("k", content: "saved")
        XCTAssertFalse(store.isDirty("k"))
        XCTAssertEqual(store.buffers["k"], "saved")
        // Editing again against the new baseline is dirty once more.
        store.setBuffer("typed-again", key: "k")
        XCTAssertTrue(store.isDirty("k"))
    }

    // MARK: Lazy tree

    func testToggleTreeDirExpandsAndCollapsesOffline() {
        let store = makeStore()
        store.toggleTreeDir("docs")
        XCTAssertTrue(store.treeExpanded.contains("docs"))
        // Offline: the lazy load caches an empty listing, never crashes.
        let children = store.treeChildren("docs")
        XCTAssertTrue(children.isEmpty)
        store.toggleTreeDir("docs")
        XCTAssertFalse(store.treeExpanded.contains("docs"))
    }

    func testEnterCodeModeSetsFlag() async {
        let store = makeStore()
        await store.enterCodeMode()
        XCTAssertTrue(store.codeMode)
        store.exitCodeMode()
        XCTAssertFalse(store.codeMode)
    }

    // MARK: Push token split

    func testOpenCodeFileDoesNotPush() {
        let store = makeStore()
        let entry = FileEntry(name: "a.swift", dir: false)
        store.openCodeFile(entry)
        XCTAssertEqual(store.openFile, entry)
        XCTAssertNil(store.pushToken)
    }

    func testOpenPushesFreshTokenEachTime() {
        let store = makeStore()
        let entry = FileEntry(name: "a.swift", dir: false)
        store.open(entry)
        let first = store.pushToken
        XCTAssertNotNil(first)
        // Re-opening the same file after a pop must push again: a fresh
        // token (new id) each time, not an equal-value no-op.
        store.open(entry)
        let second = store.pushToken
        XCTAssertNotNil(second)
        XCTAssertNotEqual(first?.id, second?.id)
    }

    // MARK: Write result mapping (A2 conflict)

    func testMapWriteErrorConflict() {
        // The bridge's 409 arrives as .server(code: "conflict").
        XCTAssertEqual(FileStore.mapWriteError(
            BridgeError.server(code: "conflict", message: "file changed")),
            .conflict)
    }

    func testMapWriteErrorOtherFailures() {
        XCTAssertEqual(FileStore.mapWriteError(BridgeError.offline),
                       .failed("Can't reach your laptop. Check that Nex Bridge is running."))
        // Non-conflict server codes stay failures.
        if case .failed = FileStore.mapWriteError(
                BridgeError.server(code: "forbidden", message: "secret file")) {
            // ok
        } else {
            XCTFail("non-conflict server error must be .failed")
        }
    }

    func testDiscardBufferClearsDirtyState() {
        let store = makeStore()
        let entry = FileEntry(name: "a.swift", dir: false)
        store.openCodeFile(entry)
        store.setBuffer("edits", key: store.bufferKey(for: entry))
        XCTAssertTrue(store.isDirty(store.bufferKey(for: entry)))
        store.discardBuffer(for: entry)
        XCTAssertNil(store.buffers[store.bufferKey(for: entry)])
        XCTAssertFalse(store.isDirty(store.bufferKey(for: entry)))
    }

    // MARK: - Quick open / last file (M16 A4)

    func testLastOpenedKeyFormat() {
        XCTAssertEqual(FileStore.lastOpenedKey(root: "proj"),
                       "nexaihub.lastOpenedFile.proj")
    }

    func testFileSearchResponseDecoding() throws {
        let json = Data(#"{"query": "read", "results": [{"name": "readme.md", "path": "docs/readme.md", "size": 10, "modified": 1.5}]}"#.utf8)
        let response = try JSONDecoder().decode(FileSearchResponse.self,
                                                from: json)
        XCTAssertEqual(response.query, "read")
        XCTAssertEqual(response.results.count, 1)
        XCTAssertEqual(response.results.first?.path, "docs/readme.md")
        XCTAssertEqual(response.results.first?.id, "docs/readme.md")
    }
}