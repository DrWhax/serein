import Foundation
import GRDB
import Synchronization

/// ContinuousClock includes sleep. Only persist deadlines we have actually
/// crossed, so authorizing a frame does not write a timestamp on every read.
final class MediaClock: Sendable {
    private let anchor = Mutex<(time: Int64, instant: ContinuousClock.Instant)?>(nil)
    static let key = "serein.mediaExpiredThrough"

    static func sample(previous: Int64, elapsed: Int64, wall: Int64) -> Int64 {
        let (advanced, overflow) = previous.addingReportingOverflow(max(0, elapsed))
        return overflow ? .max : max(wall, advanced)
    }

    func now(_ db: Database, wall: Int64 = MessageStore.now(), instant: ContinuousClock.Instant = .now) throws -> Int64 {
        let floor = try Items.get(db, Self.key, as: Int64.self) ?? 0
        return anchor.withLock { anchor in
            guard var state = anchor else {
                let first = max(wall, floor)
                anchor = (first, instant)
                return first
            }
            let delta = state.instant.duration(to: instant).components
            let elapsed = delta.seconds * 1000 + delta.attoseconds / 1_000_000_000_000_000
            let time = Self.sample(previous: state.time, elapsed: elapsed, wall: max(wall, floor))
            // Preserve fractional milliseconds across frequent reads.
            if time > state.time {
                let advanced = state.time.addingReportingOverflow(elapsed)
                state.instant = !advanced.overflow && elapsed > 0 && time == advanced.partialValue
                    ? state.instant.advanced(by: .milliseconds(elapsed)) : max(state.instant, instant)
                state.time = time
                anchor = state
            }
            return time
        }
    }

    func checkpoint(_ db: Database, wall: Int64 = MessageStore.now(), instant: ContinuousClock.Instant = .now) throws -> Int64 {
        let time = try now(db, wall: wall, instant: instant)
        if let deadline = try Int64.fetchOne(db, sql: "SELECT max(expiresAt) FROM messages WHERE expiresAt <= ?", arguments: [time]),
           deadline > (try Items.get(db, Self.key, as: Int64.self) ?? 0) {
            try Items.set(db, Self.key, deadline)
        }
        return time
    }
}

/// References which still authorize displaying cached attachment data.
public struct MediaAvailability: Sendable, Equatable {
    public var messageIds: Set<String> = []
    public var paths: Set<String> = []
    public var messagePaths: [String: Set<String>] = [:]
    public var nextExpiration: Int64?
    public init() {}

    static func fetch(_ db: Database, now: Int64 = MessageStore.now()) throws -> MediaAvailability {
        var result = MediaAvailability()
        let rows = try Row.fetchAll(db, sql: """
            SELECT a.messageId, a.path, a.thumbnailPath, a.screenshotPath, m.expiresAt
            FROM message_attachments a JOIN messages m ON m.id = a.messageId
            WHERE COALESCE(m.json ->> '$.isErased', 0) = 0 AND (m.expiresAt IS NULL OR m.expiresAt > ?)
            """, arguments: [now])
        for row in rows {
            let id: String = row["messageId"]
            result.messageIds.insert(id)
            for column in ["path", "thumbnailPath", "screenshotPath"] {
                if let path: String = row[column] {
                    result.paths.insert(path)
                    result.messagePaths[id, default: []].insert(path)
                }
            }
            if let expiry: Int64 = row["expiresAt"] {
                result.nextExpiration = min(result.nextExpiration ?? expiry, expiry)
            }
        }
        return result
    }

    /// Checks the reference again after asynchronous decode or a save-panel interaction.
    public static func permits(_ db: Database, path: String, messageId: String? = nil, now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM message_attachments a JOIN messages m ON m.id = a.messageId
            WHERE (a.path = ? OR a.thumbnailPath = ? OR a.screenshotPath = ?)
              AND (? IS NULL OR a.messageId = ?) AND COALESCE(m.json ->> '$.isErased', 0) = 0
              AND (m.expiresAt IS NULL OR m.expiresAt > ?))
            """, arguments: [path, path, path, messageId, messageId, now]) ?? false
    }
}

extension MediaAvailability {
    /// Exports an attachment after the save panel: in one writer transaction, the message's own reference to
    /// the file is checked again (the message may have expired, or been deleted, while the panel
    /// was open; another message referencing the same file does not count), then the plaintext
    /// is written.
    public static func export(_ a: MessageAttachment, of messageId: String, to url: URL, database: SignalDatabase,
                              store: AttachmentStore) throws {
        guard let path = a.path else { throw AttachmentStoreError.invalidPath("") }
        // A WAL read snapshot would allow deletion to commit while the file is being written.
        // Serialize the authorization and export with revocation writes.
        let exported = try database.pool.write { db in
            guard try permits(db, path: path, messageId: messageId, now: database.mediaClock.checkpoint(db)) else { return false }
            try store.export(a, to: url)
            return true
        }
        // A refusal must commit the expiry checkpoint too.
        if !exported { throw AttachmentStoreError.invalidPath(path) }
    }

    /// `export` for a story's media: the story must also still be one the feed shows, within its
    /// 24 hours and not deleted for everyone (StoryFeed; expired stories are deleted by a
    /// periodic sweep, so the row alone does not say so).
    public static func exportStory(_ a: MessageAttachment, storyId: String, to url: URL, database: SignalDatabase, store: AttachmentStore,
                                   now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) throws {
        guard let path = a.path else { throw AttachmentStoreError.invalidPath("") }
        try database.pool.write { db in
            let live = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM messages WHERE id = ? AND type = 'story' AND coalesce(expirationStartTimestamp, sent_at) + ? > ?
                  AND coalesce(json ->> '$.deletedForEveryone', 0) = 0)
                """, arguments: [storyId, StoryStore.day, now]) ?? false
            guard live, try permits(db, path: path, messageId: storyId, now: now) else { throw AttachmentStoreError.invalidPath(path) }
            try store.export(a, to: url)
        }
    }
}

extension SignalDatabase {
    public func mediaDelay(until deadline: Int64) async throws -> Int64 {
        try await pool.read { [mediaClock] db in
            let time = try mediaClock.now(db)
            return deadline <= time ? 1 : deadline - time
        }
    }

    public func mediaPermitted(path: String, messageId: String?) throws -> Bool {
        let allowed = try pool.read { db in
            try MediaAvailability.permits(db, path: path, messageId: messageId, now: mediaClock.now(db))
        }
        if !allowed { _ = try pool.write { try mediaClock.checkpoint($0) } }
        return allowed
    }

    public func checkpointMediaExpiration() async throws {
        _ = try await pool.write { [mediaClock] in try mediaClock.checkpoint($0) }
    }

    public func mediaAvailabilityUpdates() -> AsyncThrowingStream<MediaAvailability, Error> {
        observe { [mediaClock] in try MediaAvailability.fetch($0, now: mediaClock.now($0)) }
    }
    public func mediaAvailability() async throws -> MediaAvailability {
        try await pool.write { [mediaClock] in try MediaAvailability.fetch($0, now: mediaClock.checkpoint($0)) }
    }
}
