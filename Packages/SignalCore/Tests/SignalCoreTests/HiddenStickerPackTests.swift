// Hidden sticker packs (8.37): hiding removes a received pack from the Sticker manager (and
// uninstalls it first), installing it again or deleting it unhides it, and the storage service
// syncs HiddenStickerPackRecord both ways with tombstones.

import Foundation
import GRDB
import SignalProtos
import Testing
@testable import SignalCore

@Suite struct HiddenStickerPackTests {
    static let packId = String(repeating: "ab", count: 16)
    static let packKey = Data(repeating: 7, count: 32).base64EncodedString()

    /// A received pack: known from a message that refers to it, downloaded.
    static func receivedPack(_ db: Database, status: String = "downloaded") throws {
        try db.execute(sql: """
            INSERT INTO sticker_packs (id, key, author, coverStickerId, createdAt, downloadAttempts, status, stickerCount, title)
            VALUES (?, ?, 'Pond', 0, 1, 0, ?, 1, 'Frogs')
            """, arguments: [packId, packKey, status])
        try db.execute(sql: "INSERT INTO sticker_references (messageId, packId, stickerId, isUnresolved) VALUES ('m1', ?, 0, 0)", arguments: [packId])
    }

    static func hiddenRow(_ db: Database) throws -> (packKey: String?, unhiddenAt: Int64?, needsSync: Int)? {
        try Row.fetchOne(db, sql: "SELECT * FROM hidden_sticker_packs WHERE packId = ?", arguments: [packId])
            .map { ($0["packKey"], $0["unhiddenAtTimestampMs"], $0["storageNeedsSync"]) }
    }

    @Test func hidingTakesThePackOutOfReceivedUntilItIsInstalled() throws {
        let (db, _) = try LinkedClient.temporaryDatabase()
        try db.pool.write { db in
            try Self.receivedPack(db)
            #expect(try Stickers.managerState(db).received.map(\.id) == [Self.packId])
            #expect(try Stickers.hideSQL(db, packId: Self.packId, packKey: Self.packKey))
            #expect(!(try Stickers.hideSQL(db, packId: Self.packId, packKey: Self.packKey)))   // already hidden
            let state = try Stickers.managerState(db)
            #expect(state.received.isEmpty && state.hiddenPackIds == [Self.packId])
            #expect(try Self.hiddenRow(db)?.packKey == Self.packKey && Self.hiddenRow(db)?.needsSync == 1)

            // Installing unhides it: a tombstone for storage.
            try Stickers.installSQL(db, packId: Self.packId, timestamp: 5)
            let row = try #require(try Self.hiddenRow(db))
            #expect(row.unhiddenAt != nil && row.needsSync == 1)
            #expect(try Stickers.managerState(db).received.map(\.id) == [Self.packId])

            // Hiding again revives the tombstone with its key.
            try Stickers.uninstallSQL(db, packId: Self.packId, timestamp: 6)
            #expect(try Stickers.hideSQL(db, packId: Self.packId, packKey: nil))
            #expect(try Self.hiddenRow(db)?.unhiddenAt == nil)
        }
    }

    @Test func deletingThePackUnhidesIt() throws {
        let (db, _) = try LinkedClient.temporaryDatabase()
        try db.pool.write { db in
            try Self.receivedPack(db)
            try Stickers.hideSQL(db, packId: Self.packId, packKey: Self.packKey)
            _ = try Stickers.deleteReference(db, messageId: "m1", packId: Self.packId)
            #expect(try Stickers.status(db, Self.packId) == nil)
            #expect(try Self.hiddenRow(db)?.unhiddenAt != nil)
            #expect(try Stickers.hiddenPackIds(db).isEmpty)
        }
    }

    /// Hiding an installed pack uninstalls it and tells our other devices.
    @Test func hidingAnInstalledPackUninstallsIt() async throws {
        try await LinkedClient.with { c in
            try await c.database.pool.write { db in try Self.receivedPack(db, status: "installed") }
            #expect(try await c.stickers.hide(packId: Self.packId))
            let (status, hidden) = try await c.database.pool.read { db in (try Stickers.status(db, Self.packId), try Stickers.hiddenPackIds(db)) }
            #expect(status == .downloaded && hidden == [Self.packId])
            let removal = try await c.server.json("waitForSyncMessage", ["kind": "stickerPackOperation"])
            #expect((removal["stickerPackOperation"] as? [[String: Any]])?.first?["type"] as? String == "remove")
            try await c.stickers.unhide(packId: Self.packId)
            #expect(try await c.database.pool.read { db in try Stickers.hiddenPackIds(db) }.isEmpty)
        }
    }

    @Test func storageRecordsRoundTrip() async throws {
        try await LinkedClient.with { c in
            let now = MessageStore.now()
            let ctx = StorageMergeContext(account: c.account, version: 3, isFirstSync: false, now: now, messageQueueTime: 45 * 86_400_000,
                                          binaryServiceIds: true, sender: c.messenger.sender)
            let live = { () -> Signalservice_HiddenStickerPackRecord in
                var r = Signalservice_HiddenStickerPackRecord()
                r.packID = Data(hex: Self.packId)!
                r.packKey = Data(base64Encoded: Self.packKey)!
                return r
            }()
            try await c.database.pool.write { db in
                let result = try StorageRecords.mergeHiddenStickerPack(db, live, storageID: "s1", ctx: ctx)
                #expect(!result.shouldDrop)
                #expect(try Stickers.hiddenPackIds(db) == [Self.packId])
                // What we would upload: the same record, under its storage id.
                let entry = try #require(try StorageRecords.hiddenStickerPackEntries(db, ctx: ctx).first)
                #expect(entry.storageID == "s1" && !entry.needsSync && !entry.drop && entry.owner == .hiddenStickerPack(Self.packId))
                #expect(entry.record.hiddenStickerPack == live)

                // Another device unhid it: a tombstone, no key.
                var tombstone = Signalservice_HiddenStickerPackRecord()
                tombstone.packID = live.packID
                tombstone.unhiddenAtTimestamp = UInt64(now - 1_000)
                _ = try StorageRecords.mergeHiddenStickerPack(db, tombstone, storageID: "s2", ctx: ctx)
                #expect(try Stickers.hiddenPackIds(db).isEmpty)
                let t = try #require(try StorageRecords.hiddenStickerPackEntries(db, ctx: ctx).first)
                #expect(t.record.hiddenStickerPack.packKey.isEmpty && t.record.hiddenStickerPack.unhiddenAtTimestamp == UInt64(now - 1_000) && !t.drop)

                // An expired tombstone is deleted.
                tombstone.unhiddenAtTimestamp = UInt64(now - 46 * 86_400_000)
                #expect(try StorageRecords.mergeHiddenStickerPack(db, tombstone, storageID: "s3", ctx: ctx).shouldDrop)
                #expect(try Self.hiddenRow(db) == nil)

                // A live record needs its key.
                var keyless = live
                keyless.packKey = Data()
                #expect(throws: StorageServiceError.self) { try StorageRecords.mergeHiddenStickerPack(db, keyless, storageID: "s4", ctx: ctx) }
            }
        }
    }
}
