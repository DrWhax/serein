// Encrypted local database: SQLCipher via GRDB, WAL mode, schema = latest
// upstream Signal Desktop schema (UpstreamSchema.generated.swift).

import Foundation
import GRDB

public final class SignalDatabase: Sendable {
    public let pool: DatabasePool
    let mediaClock = MediaClock()

    /// Opens (creating if needed) the database at `url`, keyed with a raw 256-bit key.
    public init(url: URL, key: Data) throws {
        precondition(key.count == 32)
        var config = Configuration()
        let rawKey = "x'\(key.hex)'"
        config.prepareDatabase { db in
            try db.usePassphrase(rawKey)
            try db.execute(sql: "PRAGMA synchronous = FULL")
        }
        pool = try DatabasePool(path: url.path, configuration: config)
        try Self.migrator.migrate(pool)
        try pool.write { db in try PlaintextExport.recoverInterrupted(db) }
    }

    /// Opens the database with the key held in `keyStore`.
    public convenience init(url: URL, keyStore: any DatabaseKeyStore) throws {
        try self.init(url: url, key: try keyStore.loadOrCreateKey())
    }

    static var migrator: DatabaseMigrator {
        var m = DatabaseMigrator()
        // Upstream schema version 1870 (ts/sql/migrations), reproduced in one step:
        // SignalSafe never opens Signal Desktop databases, so legacy migrations are not needed.
        m.registerMigration("upstream-1870") { db in
            for statement in UpstreamSchema.statements { try db.execute(sql: statement) }
        }
        m.registerMigration("serein-send-log-authorization") { db in
            try db.execute(sql: """
                CREATE TABLE serein_sendLogAuthorization (
                    payloadId INTEGER PRIMARY KEY REFERENCES sendLogPayloads(id) ON DELETE CASCADE,
                    groupId BLOB NOT NULL,
                    story INTEGER NOT NULL
                )
                """)
        }
        m.registerMigration("serein-attachment-download-leases") { db in
            try db.execute(sql: "ALTER TABLE attachment_downloads ADD COLUMN leaseId TEXT NOT NULL DEFAULT ''")
            try db.execute(sql: "UPDATE attachment_downloads SET leaseId = lower(hex(randomblob(16)))")
        }
        // The files of deleted attachment rows (an expired, deleted or erased message), deleted
        // right after the transaction (upstream cleanupAllMessageAttachmentFiles) by
        // AttachmentStore.deletePendingFiles, unless something else still refers to them.
        m.registerMigration("serein-pending-file-deletes") { db in
            try db.execute(sql: "CREATE TABLE serein_pendingFileDeletes (path TEXT PRIMARY KEY NOT NULL)")
            try db.execute(sql: """
                CREATE TRIGGER serein_message_attachments_files AFTER DELETE ON message_attachments BEGIN
                    INSERT OR IGNORE INTO serein_pendingFileDeletes (path)
                    SELECT p FROM (SELECT OLD.path AS p UNION SELECT OLD.thumbnailPath UNION SELECT OLD.screenshotPath
                                   UNION SELECT OLD.downloadPath) WHERE p IS NOT NULL;
                END
                """)
        }
        // Upstream 1890-hidden-sticker-packs (8.37). 1880-linked-devices is for Desktop as a
        // primary device, which Serein does not support.
        m.registerMigration("upstream-1890-hidden-sticker-packs") { db in
            try db.execute(sql: """
                CREATE TABLE hidden_sticker_packs (
                  packId TEXT NOT NULL,
                  packKey TEXT,
                  unhiddenAtTimestampMs INTEGER,
                  storageID TEXT,
                  storageVersion INTEGER,
                  storageUnknownFields BLOB,
                  storageNeedsSync INTEGER NOT NULL DEFAULT 0,

                  PRIMARY KEY (packId)
                ) STRICT
                """)
        }
        // Upstream 1910-profiles (8.39): the etag of a profile fetched as v2.
        m.registerMigration("upstream-1910-profiles") { db in
            try db.execute(sql: """
                CREATE TABLE profiles (
                  conversationId TEXT NOT NULL
                    REFERENCES conversations(id) ON DELETE CASCADE,
                  etag BLOB,
                  etagProfileKeyVersion TEXT,
                  etagStateHash BLOB,

                  PRIMARY KEY (conversationId)
                ) STRICT
                """)
        }
        // Envelopes the parser did not finish in time, and those the app did not survive
        // (MessageReceiver).
        m.registerMigration("serein-unprocessed-retries") { db in
            try db.execute(sql: "ALTER TABLE unprocessed ADD COLUMN parserTimeouts INTEGER NOT NULL DEFAULT 0")
            try db.execute(sql: "ALTER TABLE unprocessed ADD COLUMN unfinished INTEGER NOT NULL DEFAULT 0")
        }
        m.registerMigration("serein-resource-accounting") { db in
            try ResourceAccounting.install(db)
            try db.execute(sql: "CREATE INDEX serein_draft_quote ON conversations(json_extract(json, '$.quotedMessageId')) WHERE json_extract(json, '$.quotedMessageId') IS NOT NULL")
            try db.execute(sql: "CREATE INDEX serein_quote_source ON messages(json_extract(json, '$.quote.id')) WHERE json_extract(json, '$.quote.id') IS NOT NULL")
        }
        return m
    }

    public var tableNames: [String] {
        get throws {
            try pool.read { try String.fetchAll($0, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name") }
        }
    }
}

struct ItemBox<T> { var id: String?; var value: T }
extension ItemBox: Decodable where T: Decodable {}
extension ItemBox: Encodable where T: Encodable {}

/// The upstream `items` key-value table: `json = {"id": key, "value": value}`.
public enum Items {
    public static func get<T: Decodable>(_ db: Database, _ key: String, as: T.Type = T.self) throws -> T? {
        guard let json = try String.fetchOne(db, sql: "SELECT json FROM items WHERE id = ?", arguments: [key]) else { return nil }
        return try JSONDecoder().decode(ItemBox<T>.self, from: Data(json.utf8)).value
    }

    public static func set<T: Encodable>(_ db: Database, _ key: String, _ value: T) throws {
        let json = String(decoding: try JSONEncoder().encode(ItemBox(id: key, value: value)), as: UTF8.self)
        try db.execute(sql: "INSERT INTO items (id, json) VALUES (?, ?) ON CONFLICT(id) DO UPDATE SET json = excluded.json",
                       arguments: [key, json])
    }

    public static func remove(_ db: Database, _ key: String) throws {
        try db.execute(sql: "DELETE FROM items WHERE id = ?", arguments: [key])
    }
}
