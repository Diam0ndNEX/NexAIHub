import Foundation

/// Pure last-write-wins helpers for bridge conversation sync (M9, TASK.md).
/// Free of stores and networking so they can be unit tested; the orchestration
/// lives in ConversationStore.sync().
enum ConversationSync {

    /// LWW merge: the remote copy wins only when strictly newer.
    /// Equal timestamps mean both sides already agree, so local wins.
    static func merge(local: Conversation?, remote: Conversation) -> Conversation {
        guard let local else { return remote }
        return remote.updatedAt > local.updatedAt ? remote : local
    }

    /// Tombstone resolution: a deleted remote wins unless the local copy is
    /// strictly newer than the tombstone (a newer local edit survives).
    static func tombstoneKeepsLocal(local: Conversation?, tombstonedAt: Date) -> Bool {
        guard let local else { return false }
        return local.updatedAt > tombstonedAt
    }

    /// True when a remote summary is newer than the local copy (or missing),
    /// i.e. the full remote object is worth fetching.
    static func remoteIsNewer(local: Conversation?, updatedAt: Date) -> Bool {
        guard let local else { return true }
        return updatedAt > local.updatedAt
    }
}