import Foundation
import GRDB

/// Logical byte commitments, maintained in the writer's transaction. Local
/// files referenced more than once count more than once. Accounting is for
/// automatic admission, never a reason to discard messages or manual work.
enum ResourceAccounting {
    static let automaticLimit: Int64 = 16 << 30

    static func fits(_ costs: [Int64], limit: Int64 = automaticLimit) -> Bool {
        var left = limit
        for cost in costs {
            guard cost >= 0, cost <= left else { return false }
            left -= cost
        }
        return left >= 0
    }

    static func install(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE serein_exportStages(
                id TEXT PRIMARY KEY, parent TEXT NOT NULL, device INTEGER NOT NULL,
                inode INTEGER NOT NULL, bytes INTEGER NOT NULL CHECK(bytes >= 0)
            ) STRICT;
            CREATE TABLE serein_resourceBytes(kind TEXT PRIMARY KEY, bytes INTEGER NOT NULL) STRICT;
            """)
        // The same cost expression seeds existing installations and computes
        // changes on inserts, upserts, cascading deletions and rollbacks.
        let sources = [
            ("message_attachments", "media", "CASE WHEN @path IS NULL THEN 0 ELSE MAX(0,@size) END"),
            ("message_attachments", "previews", "MAX(0,IFNULL(@thumbnailSize,0))+MAX(0,IFNULL(@screenshotSize,0))+MAX(0,IFNULL(@backupThumbnailSize,0))"),
            ("stickers", "stickers", "MAX(0,IFNULL(@size,0))"),
            ("jobs", "jobs", "IFNULL(length(CAST(@data AS BLOB)),0)"),
            ("unprocessed", "inbox", "length(@content)"),
            ("serein_exportStages", "temporary", "@bytes")
        ]
        for (table, kind, expression) in sources {
            let base = expression.replacingOccurrences(of: "@", with: "")
            let old = expression.replacingOccurrences(of: "@", with: "OLD.")
            let new = expression.replacingOccurrences(of: "@", with: "NEW.")
            try db.execute(sql: "INSERT INTO serein_resourceBytes SELECT ?, IFNULL(SUM(\(base)),0) FROM \(table)", arguments: [kind])
            for (event, delta) in [("INSERT", new), ("DELETE", "-(\(old))"), ("UPDATE", "(\(new))-(\(old))")] {
                try db.execute(sql: """
                    CREATE TRIGGER serein_\(kind)_\(event) AFTER \(event) ON \(table) BEGIN
                        UPDATE serein_resourceBytes SET bytes = bytes + (\(delta)) WHERE kind = '\(kind)';
                    END
                    """)
            }
        }
    }

    static func allowsAutomatic(_ db: Database, queued: Int64, adding: Int64, limit: Int64 = automaticLimit) throws -> Bool {
        let costs = try Int64.fetchAll(db, sql: "SELECT bytes FROM serein_resourceBytes")
        return costs.count == 6 && fits(costs + [queued, adding], limit: limit)
    }
}
