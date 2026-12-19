// Verification/Attachments/Attachments/HandoffCases.lean. Hold a selected job across
// committed database transitions. The writer receives a stand-in for a validated file.
// BoundaryReviewRegressionTests exercises overlapping real downloads and cancellation.
import Foundation
import GRDB
import LibSignalClient
import Testing
@testable import SignalCore

@Suite(.enabled(if: AttachmentsOracle.available, "build the oracle: Tools/verify-attachments.sh"))
struct AttachmentHandoffConformanceTests {
    private enum Mode: String, CaseIterable {
        case current, requeue, unlink, relink, residue, oldFirst, newFirst, kept
    }
    private enum Change: String, CaseIterable { case live, source, erase, expire, cancel }

    @Test func publicationHandoff() async throws {
        let cases = Mode.allCases.flatMap { mode in
            Change.allCases.compactMap { change -> (Mode, Change)? in
                // A finished file is no longer a pending pointer to replace or cancel.
                if mode == .kept && (change == .source || change == .cancel) { return nil }
                return (mode, change)
            }
        }
        let lines = cases.map { "\($0.0.rawValue) \($0.1.rawValue)" }
        let model = try AttachmentsOracle.call("handoff", lines)
        try #require(model.count == cases.count && cases.count == 38)
        for (i, (mode, change)) in cases.enumerated() {
            let actual = try await QueueRig.withDatabase { database in
                try exercise(database, mode, change)
            }
            try #require(model[i] == actual, "disagree \(lines[i]): model \(model[i]) | Swift \(actual)")
        }
    }

    private func exercise(_ database: SignalDatabase, _ mode: Mode, _ change: Change) throws -> String {
        let account = Account(aci: UUID().uuidString.lowercased(), pni: nil, number: "+14155550100",
            deviceId: 2, password: "first", deviceName: "rig", aciIdentity: .generate(), pniIdentity: nil,
            aciRegistrationId: 1, pniRegistrationId: nil, profileKey: nil, masterKey: nil,
            accountEntropyPool: nil, readReceipts: false)
        let (conversation, message) = try database.pool.write { db in
            try account.save(db)
            let conversation = try MessageStore.privateConversation(db, serviceId: "peer")
            let message = try MessageStore.insert(db, .init(conversationId: conversation, type: "incoming",
                body: "", sentAt: 1, source: "peer", sourceDevice: 1, serverGuid: nil,
                serverTimestamp: nil, unidentified: false))
            return (conversation, message)
        }
        let location = MessageAttachments.Location(messageId: message, type: .attachment, order: 0)
        func save(_ db: Database, _ a: MessageAttachment) throws {
            try MessageAttachments.upsert(db, location, conversationId: conversation, sentAt: 1,
                                          receivedAt: 1, messageType: "incoming", a)
        }
        func enqueue(_ db: Database) throws {
            let a = try #require(try MessageAttachments.fetch(db, location))
            try AttachmentDownloads.add(db, .init(messageId: message, attachmentType: .attachment,
                signature: a.signature, receivedAt: 1, sentAt: 1, attachment: a))
        }
        func selected(_ db: Database) throws -> AttachmentDownloadJob? {
            try AttachmentDownloads.next(db, limit: 1, prioritize: [], now: MessageStore.now()).first
        }
        let original = try database.pool.write { db in
            var a = MessageAttachment(contentType: "application/octet-stream", size: 3)
            a.pending = true
            a.digest = "digest"
            a.key = "first-source"
            try save(db, a)
            try enqueue(db)
            return try #require(try selected(db))
        }
        let oldLease = try #require(original.leaseId)
        func lease(_ db: Database) throws -> String? {
            try String.fetchOne(db, sql: "SELECT leaseId FROM attachment_downloads WHERE messageId = ?",
                                arguments: [message])
        }
        func complete(_ job: AttachmentDownloadJob, _ path: String) throws {
            try database.pool.write { db in
                let before = try lease(db)
                try AttachmentDownloadManager.replace(db, job: job) { current in
                    var result = current
                    result.path = path
                    result.localKey = "local"
                    result.pending = false
                    return result
                }
                try AttachmentDownloadManager.finish(db, job: job)
                // Compare exact UUIDs too. Replacing a different job with yet another
                // fresh one would be invisible in the old/new labels sent to Lean.
                if before != job.leaseId { #expect(try lease(db) == before) }
            }
        }
        func retry() throws {
            if let job = try database.pool.read(selected) { try complete(job, "1") }
        }
        if mode == .kept { try complete(original, "0") }
        try database.pool.write { db in
            switch change {
            case .erase: try MessageStore.updateJSON(db, messageId: message) { $0["isErased"] = true }
            case .expire:
                try db.execute(sql: "UPDATE messages SET expirationStartTimestamp = 0, expireTimer = 1 WHERE id = ?",
                               arguments: [message])
            case .source:
                var a = try #require(try MessageAttachments.fetch(db, location))
                a.key = "second-source"
                try save(db, a)
            case .live, .cancel: break
            }
        }
        switch mode {
        case .current: break
        case .requeue: try database.pool.write(enqueue)
        default:
            try database.pool.write { try Unlinking.removeAllConfiguration($0) }
            if mode == .residue { try database.pool.write(enqueue) }
            if mode != .unlink {
                try database.pool.write { db in
                    try Unlinking.prepareRelink(db)
                    var replacement = account
                    replacement.password = "second"
                    replacement.aciIdentity = .generate()
                    try replacement.save(db)
                }
                if mode == .oldFirst || mode == .newFirst { try database.pool.write(enqueue) }
            }
        }
        if change == .cancel {
            try database.pool.write { db in
                if let job = try selected(db) { try AttachmentDownloads.remove(db, job) }
                var a = try #require(try MessageAttachments.fetch(db, location))
                a.pending = false
                try save(db, a)
            }
        }
        func observe() throws -> String {
            try database.pool.read { db in
                let current = try lease(db)
                let label = current == nil ? "-" : current == oldLease ? "old" : "new"
                let a = try #require(try MessageAttachments.fetch(db, location))
                let fetched = try MediaAvailability.fetch(db)
                var visible = ""
                for path in ["0", "1"] {
                    let allowed = try MediaAvailability.permits(db, path: path, messageId: message)
                    #expect(allowed == (fetched.messagePaths[message]?.contains(path) == true))
                    visible += allowed ? "1" : "0"
                }
                return "\(label),\(a.pending == true ? 1 : 0),\(a.path ?? "-"),\(visible)"
            }
        }
        if mode == .newFirst { try retry() }
        try complete(original, "0")
        let first = try observe()
        try retry()
        let next = try observe()
        try complete(original, "0")
        return try "\(first) / \(next) / \(observe())"
    }
}
