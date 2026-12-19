// Attachments at rest (ts/util/attachmentPath.node.ts, ts/windows/attachments.ts): every file
// under the attachments directory is a locally encrypted v2 blob named
// `<2 hex>/<64 hex>` (createName + getRelativePath). Saving one out decrypts it and marks the
// copy as downloaded from the internet (com.apple.quarantine, set through URL resource values).

import Foundation
import GRDB

public enum AttachmentStoreError: Error, Equatable {
    case invalidPath(String)
}

public struct AttachmentStore: Sendable {
    public let root: URL

    public init(root: URL) throws {
        self.root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    /// `createName` + `getRelativePath`
    public static func newRelativePath() -> String {
        let name = SignalCrypto.randomBytes(32).hexString
        return "\(name.prefix(2))/\(name)"
    }

    /// Only paths of our own shape resolve, so a stored path can never escape the root.
    public func url(_ relativePath: String) throws -> URL {
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        let hex = Set("0123456789abcdef")
        guard parts.count == 2, parts[0].count == 2, parts[1].count == 64, parts[1].hasPrefix(parts[0]),
              parts[1].allSatisfy({ hex.contains($0) }) else { throw AttachmentStoreError.invalidPath(relativePath) }
        return root.appendingPathComponent(String(parts[0]), isDirectory: true).appendingPathComponent(String(parts[1]))
    }

    /// Writes a blob under a fresh name; returns the relative path.
    public func write(_ blob: Data) throws -> String {
        let path = Self.newRelativePath()
        let u = try url(path)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Class C (until first unlock), as Signal-iOS: class A (.completeFileProtection) refuses
        // writes while the Mac is locked, so attachments arriving then could not be saved. The
        // blob is already encrypted under its own local key.
        try blob.write(to: u, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return path
    }

    public func read(_ relativePath: String) throws -> Data { try Data(contentsOf: try url(relativePath)) }

    /// Every stored file's relative path (`xx/<64 hex>`).
    func allPaths() throws -> [String] {
        let fm = FileManager.default
        var out: [String] = []
        for dir in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] where dir.count == 2 {
            for name in (try? fm.contentsOfDirectory(atPath: root.appendingPathComponent(dir).path)) ?? [] {
                let p = dir + "/" + name
                if (try? url(p)) != nil { out.append(p) }
            }
        }
        return out
    }

    /// `cleanupOrphanedAttachments`: files no message attachment, sticker or avatar refers to
    /// (left by erased messages, replaced stickers, failed writes). Returns how many went.
    @discardableResult
    public func deleteOrphans(_ db: Database) throws -> Int {
        var referenced = Set(try String.fetchAll(db, sql: """
            SELECT path FROM message_attachments WHERE path IS NOT NULL
            UNION SELECT thumbnailPath FROM message_attachments WHERE thumbnailPath IS NOT NULL
            UNION SELECT screenshotPath FROM message_attachments WHERE screenshotPath IS NOT NULL
            UNION SELECT downloadPath FROM message_attachments WHERE downloadPath IS NOT NULL
            UNION SELECT path FROM stickers WHERE path IS NOT NULL
            UNION SELECT json ->> '$.avatar.path' FROM conversations WHERE json ->> '$.avatar.path' IS NOT NULL
            UNION SELECT json ->> '$.profileAvatar.path' FROM conversations WHERE json ->> '$.profileAvatar.path' IS NOT NULL
            """))
        // Files a pending download is about to replace stay too.
        referenced.formUnion(try String.fetchAll(db, sql: "SELECT attachmentJson ->> '$.path' FROM attachment_downloads WHERE attachmentJson ->> '$.path' IS NOT NULL"))
        var removed = 0
        for p in try allPaths() where !referenced.contains(p) {
            try delete(p)
            removed += 1
        }
        return removed
    }

    /// The files of deleted attachment rows (`serein_pendingFileDeletes`), each removed unless
    /// another row still refers to it (upstream `maybeDeleteAttachmentFile`). Returns how many
    /// files went.
    @discardableResult
    public func deletePendingFiles(_ db: Database) throws -> Int {
        try deletePendingFiles(db, remove: delete)
    }

    func deletePendingFiles(_ db: Database, remove: (String) throws -> Void) throws -> Int {
        var removed = 0
        for path in try String.fetchAll(db, sql: "SELECT path FROM serein_pendingFileDeletes") {
            if try !Self.isReferenced(db, path) {
                if let file = try? url(path), FileManager.default.fileExists(atPath: file.path) {
                    do { try remove(path); removed += 1 }
                    catch { continue } // Keep the durable entry for the next sweep.
                }
            }
            try db.execute(sql: "DELETE FROM serein_pendingFileDeletes WHERE path = ?", arguments: [path])
        }
        return removed
    }

    /// Whether any attachment row, sticker, avatar or pending download refers to `path`.
    static func isReferenced(_ db: Database, _ path: String) throws -> Bool {
        try Int.fetchOne(db, sql: """
            SELECT 1 FROM message_attachments WHERE path = ?1
            UNION ALL SELECT 1 FROM message_attachments WHERE thumbnailPath = ?1
            UNION ALL SELECT 1 FROM message_attachments WHERE screenshotPath = ?1
            UNION ALL SELECT 1 FROM message_attachments WHERE downloadPath = ?1
            UNION ALL SELECT 1 FROM stickers WHERE path = ?1
            UNION ALL SELECT 1 FROM conversations WHERE json ->> '$.avatar.path' = ?1 OR json ->> '$.profileAvatar.path' = ?1
            UNION ALL SELECT 1 FROM attachment_downloads WHERE attachmentJson ->> '$.path' = ?1
            LIMIT 1
            """, arguments: [path]) != nil
    }

    public func delete(_ relativePath: String) throws {
        let u = try url(relativePath)
        if FileManager.default.fileExists(atPath: u.path) { try FileManager.default.removeItem(at: u) }
    }

    /// Encrypts `plaintext` at rest under a fresh local key.
    public func storeLocally(_ plaintext: Data) throws -> (path: String, localKey: Data, plaintextHash: String) {
        let keys = AttachmentCipher.generateKeys()
        let e = try AttachmentCipher.encrypt(plaintext, keys: keys)
        return (try write(e.blob), keys, e.plaintextHash)
    }

    /// The plaintext of a locally stored file (avatars: {path, localKey, size}).
    public func plaintext(of file: LocalFile) throws -> Data {
        guard let k = Data(base64Encoded: file.localKey) else { throw AttachmentError.missingDigest }
        return try AttachmentCipher.decryptLocal(read(file.path), localKey: k, size: file.size)
    }

    /// The plaintext of a downloaded attachment.
    public func plaintext(of a: MessageAttachment) throws -> Data? {
        guard let path = a.path, let key = a.localKey, let k = Data(base64Encoded: key) else { return nil }
        return try AttachmentCipher.decryptLocal(read(path), localKey: k, size: a.size)
    }

    /// "Save as…": writes the plaintext to `destination` and sets its quarantine properties
    /// (the agent is the app; LSQuarantineType = web download), as browsers and Electron do.
    public func export(_ a: MessageAttachment, to destination: URL, agentName: String = "Signal") throws {
        guard let data = try plaintext(of: a) else { throw AttachmentStoreError.invalidPath(a.path ?? "") }
        try data.write(to: destination, options: .atomic)
        try Self.quarantine(destination, agentName: agentName)
    }

    public static func quarantine(_ url: URL, agentName: String) throws {
        var values = URLResourceValues()
        values.quarantineProperties = [
            "LSQuarantineAgentName": agentName,
            "LSQuarantineType": "LSQuarantineTypeWebDownload",
            "LSQuarantineTimeStamp": Date(),
        ]
        var u = url
        try u.setResourceValues(values)
    }
}

/// A file in the local store (encrypted at rest): profile and group avatars.
public struct LocalFile: Sendable, Hashable {
    public var path: String
    public var localKey: String
    public var size: Int
    public init(path: String, localKey: String, size: Int) {
        self.path = path
        self.localKey = localKey
        self.size = size
    }

    /// `{path, localKey, size}` as upstream stores profileAvatar / avatar.
    static func from(_ json: Any?) -> LocalFile? {
        guard let j = json as? [String: Any], let path = j["path"] as? String, let key = j["localKey"] as? String,
              let size = (j["size"] as? Int) ?? (j["size"] as? NSNumber)?.intValue else { return nil }
        return LocalFile(path: path, localKey: key, size: size)
    }
}
