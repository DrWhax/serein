// Hidden sticker packs (upstream 8.37, migration 1890-hidden-sticker-packs; ts/sql/server/stickers.std.ts,
// markStickerPackAsHidden in ts/state/ducks/stickers.preload.ts, maybeUnhideStickerPack in
// ts/types/Stickers.preload.ts): a received pack can be hidden from the Sticker manager's
// "Stickers you received", and shown again from its list of hidden packs. A hidden pack is
// uninstalled, and kept while it is hidden; installing a pack unhides it. Unhiding leaves a tombstone
// (`unhiddenAtTimestampMs`) for the storage service, which syncs HiddenStickerPackRecord.

import Foundation
import GRDB

extension Stickers {
    /// `getAllHiddenStickerPacksActive`: the ids of the packs hidden now.
    public static func hiddenPackIds(_ db: Database) throws -> Set<String> {
        Set(try String.fetchAll(db, sql: "SELECT packId FROM hidden_sticker_packs WHERE unhiddenAtTimestampMs IS NULL OR unhiddenAtTimestampMs = 0"))
    }

    /// `markStickerPackAsHidden(packId, true)`: a new hidden pack, or a
    /// tombstone made live again. Returns false when it was hidden already or its key is unknown.
    @discardableResult
    static func hideSQL(_ db: Database, packId: String, packKey: String?) throws -> Bool {
        let local = try Row.fetchOne(db, sql: "SELECT packKey, unhiddenAtTimestampMs FROM hidden_sticker_packs WHERE packId = ?", arguments: [packId])
        if let local, (local["unhiddenAtTimestampMs"] as Int64? ?? 0) == 0 { return false }   // already hidden
        // 68f106c1: the tombstone's key, else the pack's.
        guard let key = (local?["packKey"] as String?) ?? packKey else { return false }
        try db.execute(sql: """
            INSERT INTO hidden_sticker_packs (packId, packKey, unhiddenAtTimestampMs, storageNeedsSync) VALUES (?, ?, NULL, 1)
            ON CONFLICT(packId) DO UPDATE SET packKey = excluded.packKey, unhiddenAtTimestampMs = NULL, storageNeedsSync = 1
            """, arguments: [packId, key])
        return true
    }

    /// `maybeUnhideStickerPack` / `markHiddenStickerPackDeleted`: a hidden pack becomes a
    /// tombstone. Returns whether it was hidden.
    @discardableResult
    static func unhideSQL(_ db: Database, packId: String, now: Int64 = MessageStore.now()) throws -> Bool {
        try db.execute(sql: """
            UPDATE hidden_sticker_packs SET unhiddenAtTimestampMs = ?, storageNeedsSync = 1
            WHERE packId = ? AND (unhiddenAtTimestampMs IS NULL OR unhiddenAtTimestampMs = 0)
            """, arguments: [now, packId])
        return db.changesCount > 0
    }
}

extension StickerService {
    /// `markStickerPackAsHidden(packId, true)`: hides the pack, uninstalls it if installed (with
    /// the sync message to our other devices) and uploads to the storage service. Hidden first:
    /// uninstalled first, a pack nothing refers to would be deleted. Returns whether it was
    /// hidden now.
    @discardableResult
    public func hide(packId: String) async throws -> Bool {
        let hidden = try await database.pool.write { db -> Bool in
            let key = try String.fetchOne(db, sql: "SELECT key FROM sticker_packs WHERE id = ?", arguments: [packId])
            let hidden = try Stickers.hideSQL(db, packId: packId, packKey: key)
            if try Stickers.status(db, packId) == .installed, let key {
                if try Stickers.uninstallSQL(db, packId: packId, timestamp: MessageStore.now()) {
                    try Self.queueOperationSync(db, packId: packId, packKey: key, install: false)
                }
            }
            try StorageService.scheduleUpload(db)
            return hidden
        }
        jobs?.poke()
        return hidden
    }

    /// `markStickerPackAsHidden(packId, false)` ("Unhide", "Undo"); then the pack is deleted if
    /// nothing refers to it any more (`maybeDeletePack`).
    public func unhide(packId: String) async throws {
        let paths = try await database.pool.write { db -> [String] in
            guard try Stickers.unhideSQL(db, packId: packId) else { return [] }
            try StorageService.scheduleUpload(db)
            return try Stickers.deleteReference(db, messageId: "NOT-USED", packId: packId)
        }
        for p in paths { try? store.delete(p) }
        jobs?.poke()
    }
}
