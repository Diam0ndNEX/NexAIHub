import Testing
import Foundation
@testable import NexAIHub

/// Pure last-write-wins merge rules for bridge conversation sync (M9).
@Suite("Conversation sync (LWW)")
struct ConversationSyncTests {

    private static let idA = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
    private static let idB = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!

    private func conversation(id: UUID, updatedAt: Date, title: String = "T",
                              deleted: Bool = false) -> Conversation {
        Conversation(id: id, title: title, updatedAt: updatedAt, deleted: deleted)
    }

    // MARK: - merge

    @Test("Remote strictly newer wins")
    func testRemoteNewerWins() {
        let local = conversation(id: Self.idA, updatedAt: Date(timeIntervalSince1970: 100))
        let remote = conversation(id: Self.idA, updatedAt: Date(timeIntervalSince1970: 200),
                                  title: "R")
        #expect(ConversationSync.merge(local: local, remote: remote).title == "R")
    }

    @Test("Local strictly newer wins")
    func testLocalNewerWins() {
        let local = conversation(id: Self.idA, updatedAt: Date(timeIntervalSince1970: 200))
        let remote = conversation(id: Self.idA, updatedAt: Date(timeIntervalSince1970: 100))
        #expect(ConversationSync.merge(local: local, remote: remote).updatedAt
                == Date(timeIntervalSince1970: 200))
    }

    @Test("Equal timestamps keep local (already in agreement)")
    func testEqualTimestampsKeepLocal() {
        let date = Date(timeIntervalSince1970: 100)
        let local = conversation(id: Self.idA, updatedAt: date, title: "L")
        let remote = conversation(id: Self.idA, updatedAt: date, title: "R")
        #expect(ConversationSync.merge(local: local, remote: remote).title == "L")
    }

    @Test("Missing local takes the remote copy")
    func testNilLocalTakesRemote() {
        let remote = conversation(id: Self.idA, updatedAt: Date(), title: "R")
        #expect(ConversationSync.merge(local: nil, remote: remote).id == Self.idA)
    }

    // MARK: - tombstones

    @Test("Tombstone keeps a strictly newer local edit")
    func testTombstoneKeepsNewerLocal() {
        let local = conversation(id: Self.idA, updatedAt: Date(timeIntervalSince1970: 200))
        #expect(ConversationSync.tombstoneKeepsLocal(local: local,
                                                     tombstonedAt: Date(timeIntervalSince1970: 100)))
    }

    @Test("Tombstone wins over an older local copy")
    func testTombstoneWinsOverOlderLocal() {
        let local = conversation(id: Self.idA, updatedAt: Date(timeIntervalSince1970: 100))
        #expect(!ConversationSync.tombstoneKeepsLocal(local: local,
                                                      tombstonedAt: Date(timeIntervalSince1970: 200)))
    }

    @Test("Tombstone with no local copy needs no file")
    func testTombstoneNilLocal() {
        #expect(!ConversationSync.tombstoneKeepsLocal(local: nil,
                                                      tombstonedAt: Date()))
    }

    // MARK: - fetch decision

    @Test("Remote summary newer than local triggers a fetch")
    func testRemoteIsNewer() {
        let local = conversation(id: Self.idA, updatedAt: Date(timeIntervalSince1970: 100))
        #expect(ConversationSync.remoteIsNewer(local: local,
                                               updatedAt: Date(timeIntervalSince1970: 200)))
        #expect(!ConversationSync.remoteIsNewer(local: local,
                                                updatedAt: Date(timeIntervalSince1970: 100)))
    }

    @Test("Missing local always fetches")
    func testRemoteIsNewerNilLocal() {
        #expect(ConversationSync.remoteIsNewer(local: nil, updatedAt: Date()))
    }
}