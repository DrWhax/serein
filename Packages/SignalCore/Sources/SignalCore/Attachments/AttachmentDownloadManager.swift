// ts/jobs/AttachmentDownloadManager.preload.ts + JobManager.std.ts over the upstream
// attachment_downloads table: jobs for currently visible messages first (oldest first), then
// everything else newest first; at most 6 at once; failures retry with exponential backoff
// (30 s, ×10, at most 6 h, 5 attempts); a download is verified, re-encrypted at rest, and its
// message_attachments row updated (plus a 150 px thumbnail for images, via the media service).

import Foundation
import PolicyCore
import GRDB
import MediaXPCInterface

public struct AttachmentDownloadJob: Sendable, Equatable {
    public var messageId: String
    public var attachmentType: MessageAttachmentType
    public var signature: String
    public var receivedAt: Int64
    public var sentAt: Int64
    public var attachment: MessageAttachment
    public var attempts: Int = 0
    public var retryAfter: Int64?
    public var lastAttemptTimestamp: Int64?
    public var source = "standard"
    var leaseId: String? = nil

    var ciphertextSize: Int {
        AttachmentCipher.ivLength + AttachmentCipher.aesCBCCiphertextSize(AttachmentCipher.logPadSize(attachment.size)) + AttachmentCipher.macLength
    }
}

public enum AttachmentDownloads {
    /// Count every outstanding job, including manual and active ones, when
    /// deciding whether another automatic download can be queued.
    static let automaticJobs = 4096
    static let automaticBytes = 2 * 1024 * 1024 * 1024

    static func fitsAutomaticQueue(jobs: Int, bytes: Int, adding: Int) -> Bool {
        let (sum, overflow) = bytes.addingReportingOverflow(adding)
        return VerifiedPolicy.attachment(slot: jobs >= 0 && jobs < automaticJobs,
                                         validBytes: bytes >= 0 && bytes <= automaticBytes,
                                         validCost: adding >= 0, fitsBytes: !overflow && sum <= automaticBytes)
    }

    static func hasAutomaticCapacity(_ db: Database, for attachment: MessageAttachment) throws -> Bool {
        // Limit the scan even if a pre-upgrade or manual queue is very large.
        guard let totals = try Row.fetchOne(db, sql: """
            SELECT COUNT(*) AS jobs, IFNULL(SUM(cost), 0) AS bytes FROM (
                SELECT CASE WHEN ciphertextSize BETWEEN 1 AND ? THEN ciphertextSize ELSE ? END AS cost
                FROM attachment_downloads LIMIT ?
            )
            """, arguments: [automaticBytes, automaticBytes, automaticJobs]) else { return false }
        let adding = AttachmentCipher.ivLength + AttachmentCipher.aesCBCCiphertextSize(AttachmentCipher.logPadSize(attachment.size))
            + AttachmentCipher.macLength
        let queued: Int = totals["bytes"]
        guard fitsAutomaticQueue(jobs: totals["jobs"], bytes: queued, adding: adding) else { return false }
        return try ResourceAccounting.allowsAutomatic(db, queued: Int64(queued), adding: Int64(adding))
    }

    /// `addJob` (insert or replace on the same message/type/signature).
    public static func add(_ db: Database, _ job: AttachmentDownloadJob) throws {
        try db.execute(sql: """
            INSERT INTO attachment_downloads (messageId, attachmentType, attachmentSignature, receivedAt, sentAt, contentType, size,
                attachmentJson, active, attempts, retryAfter, lastAttemptTimestamp, source, ciphertextSize, originalSource, leaseId)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT (messageId, attachmentType, attachmentSignature) DO UPDATE SET
                attachmentJson = excluded.attachmentJson, size = excluded.size, ciphertextSize = excluded.ciphertextSize,
                leaseId = excluded.leaseId, active = 0, attempts = excluded.attempts, retryAfter = excluded.retryAfter
            """, arguments: [job.messageId, job.attachmentType.rawValue, job.signature, job.receivedAt, job.sentAt, job.attachment.contentType,
                             job.attachment.size, String(decoding: try JSONEncoder().encode(job.attachment), as: UTF8.self), job.attempts,
                             job.retryAfter, job.lastAttemptTimestamp, job.source, job.ciphertextSize, job.source, UUID().uuidString])
    }

    static func job(_ row: Row) throws -> AttachmentDownloadJob? {
        guard let type = MessageAttachmentType(rawValue: row["attachmentType"]) else { return nil }
        let json: String = row["attachmentJson"]
        var job = AttachmentDownloadJob(messageId: row["messageId"], attachmentType: type, signature: row["attachmentSignature"],
                                     receivedAt: row["receivedAt"], sentAt: row["sentAt"],
                                     attachment: try JSONDecoder().decode(MessageAttachment.self, from: Data(json.utf8)),
                                     attempts: row["attempts"], retryAfter: row["retryAfter"], lastAttemptTimestamp: row["lastAttemptTimestamp"],
                                     source: row["source"])
        job.leaseId = row["leaseId"]
        return job
    }

    /// `getNextAttachmentDownloadJobs`
    public static func next(_ db: Database, limit: Int, prioritize: [String], now: Int64) throws -> [AttachmentDownloadJob] {
        var rows: [Row] = []
        if !prioritize.isEmpty {
            let marks = Array(repeating: "?", count: prioritize.count).joined(separator: ",")
            rows = try Row.fetchAll(db, sql: """
                SELECT * FROM attachment_downloads WHERE active = 0
                  AND (lastAttemptTimestamp IS NULL OR lastAttemptTimestamp <= ?) AND messageId IN (\(marks))
                ORDER BY receivedAt ASC LIMIT ?
                """, arguments: StatementArguments([now - 3_600_000] as [Int64]) + StatementArguments(prioritize) + [limit])
        }
        if rows.count < limit {
            rows += try Row.fetchAll(db, sql: """
                SELECT * FROM attachment_downloads WHERE active = 0 AND (retryAfter IS NULL OR retryAfter <= ?)
                ORDER BY receivedAt DESC LIMIT ?
                """, arguments: [now, limit - rows.count])
        }
        var seen = Set<String>()
        return try rows.compactMap { row -> AttachmentDownloadJob? in
            guard let j = try job(row), seen.insert("\(j.messageId)|\(j.attachmentType.rawValue)|\(j.signature)").inserted else { return nil }
            return j
        }
    }

    static func key(_ j: AttachmentDownloadJob) -> StatementArguments { [j.messageId, j.attachmentType.rawValue, j.signature] }

    static func setActive(_ db: Database, _ j: AttachmentDownloadJob, _ active: Bool) throws {
        try db.execute(sql: "UPDATE attachment_downloads SET active = ? WHERE messageId = ? AND attachmentType = ? AND attachmentSignature = ? AND (? IS NULL OR leaseId = ?)",
                       arguments: [active ? 1 : 0] + key(j) + [j.leaseId, j.leaseId])
    }

    static func remove(_ db: Database, _ j: AttachmentDownloadJob) throws {
        try db.execute(sql: "DELETE FROM attachment_downloads WHERE messageId = ? AND attachmentType = ? AND attachmentSignature = ? AND (? IS NULL OR leaseId = ?)",
                       arguments: key(j) + [j.leaseId, j.leaseId])
    }

    static func retryLater(_ db: Database, _ j: AttachmentDownloadJob, now: Int64) throws {
        try db.execute(sql: """
            UPDATE attachment_downloads SET active = 0, attempts = ?, retryAfter = ?, lastAttemptTimestamp = ?
            WHERE messageId = ? AND attachmentType = ? AND attachmentSignature = ? AND (? IS NULL OR leaseId = ?)
            """, arguments: [j.attempts + 1, now + AttachmentDownloadManager.backoff(attempt: j.attempts + 1), now] + key(j) + [j.leaseId, j.leaseId])
    }

    /// Startup: jobs left active by a crash become runnable again.
    public static func resetActive(_ db: Database) throws { try db.execute(sql: "UPDATE attachment_downloads SET active = 0 WHERE active = 1") }

    public static func count(_ db: Database) throws -> Int { try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM attachment_downloads") ?? 0 }
}

public enum AttachmentDownloadError: Error, Equatable {
    case tooBig(Int)
    case missingPointer
    case permanent(Int)
}

/// Reservations for simultaneous transfers, released when a physical task
/// finishes. Count the response (including the overrun byte), a plaintext
/// copy for media inspection, the local encrypted blob and relative work.
struct DownloadBudget: Equatable, Sendable {
    let jobs: Int, memory: Int, disk: Int, work: Int
    static let limits = Self(jobs: AttachmentDownloadManager.maxConcurrentJobs, memory: 256 << 20,
                             disk: 192 << 20, work: 8)
    static let empty = Self(jobs: 0, memory: 0, disk: 0, work: 0)

    static func charge(_ job: AttachmentDownloadJob) -> Self {
        let a = job.attachment
        let cost = AttachmentPolicy.isVideo(a.contentType) ? 3 : AttachmentPolicy.isImage(a.contentType) ? 2 : 1
        let bytes = min(limits.memory, job.ciphertextSize)
        // A single large file allowed by remote policy can run alone.
        let copy = cost > 1 ? min(limits.memory, max(0, a.size)) : 0
        return Self(jobs: 1, memory: min(limits.memory, bytes + (64 << 10) + 1 + copy),
                    disk: min(limits.disk, bytes), work: cost)
    }

    func adding(_ cost: Self) -> Self? {
        guard cost.jobs <= Self.limits.jobs - jobs, cost.memory <= Self.limits.memory - memory,
              cost.disk <= Self.limits.disk - disk, cost.work <= Self.limits.work - work else { return nil }
        return Self(jobs: jobs + cost.jobs, memory: memory + cost.memory,
                    disk: disk + cost.disk, work: work + cost.work)
    }

    /// Keep priority order. A deferred head starts when existing jobs finish.
    func admitted(_ candidates: [AttachmentDownloadJob]) -> [AttachmentDownloadJob] {
        var total = self, batch: [AttachmentDownloadJob] = []
        for job in candidates {
            guard let next = total.adding(Self.charge(job)) else { break }
            total = next
            batch.append(job)
        }
        return batch
    }
}

public actor AttachmentDownloadManager {
    public static let maxConcurrentJobs = 6
    public static let maxAttempts = 5

    /// `exponentialBackoffSleepTime` with DEFAULT_RETRY_CONFIG (ms).
    public static func backoff(attempt: Int) -> Int64 {
        let first: [Int64] = [30_000], multiplier = 10.0, maxBackoff = 6 * 3_600_000.0
        if attempt - 1 < first.count { return first[attempt - 1] }
        let last = Double(first.last!)
        return Int64(min(maxBackoff, (last / multiplier) * pow(multiplier, Double(attempt - first.count + 1))))
    }

    let db: DatabaseWriter
    let http: HTTPClient
    let endpoints: ServiceEndpoints
    let store: AttachmentStore
    let media: (any MediaProcessing)?
    /// The paid media tier, for attachments the primary backed up (link and sync).
    let mediaTier: BackupMediaTier?
    var active: [String: Task<Void, Never>] = [:]
    private var reservations: [String: DownloadBudget] = [:]
    private var tickRequested = false
    var visibleMessages: [String] = []
    var running = false
    var starting = false
    var generation: UInt64 = 0
    var selecting = false
    var draining = 0
    var stateWaiters: [CheckedContinuation<Void, Never>] = []
    var wake: Task<Void, Never>?
    /// Test hook: the clock.
    var clock: @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    var onUpdate: (@Sendable (String) -> Void)?
    /// Test seam after validation and the first cancellation check, before the writer resumes.
    var beforePublication: (@Sendable () async -> Void)?
    func setBeforePublication(_ hook: (@Sendable () async -> Void)?) { beforePublication = hook }

    public init(db: DatabaseWriter, http: HTTPClient, endpoints: ServiceEndpoints, store: AttachmentStore, media: (any MediaProcessing)?) {
        self.init(db: db, http: http, endpoints: endpoints, store: store, media: media, mediaTier: nil)
    }

    init(db: DatabaseWriter, http: HTTPClient, endpoints: ServiceEndpoints, store: AttachmentStore, media: (any MediaProcessing)?, mediaTier: BackupMediaTier?) {
        self.db = db
        self.http = http
        self.endpoints = endpoints
        self.store = store
        self.media = media
        self.mediaTier = mediaTier
    }

    /// Called with a message id whenever one of its attachments changes.
    public func setOnUpdate(_ f: @escaping @Sendable (String) -> Void) { onUpdate = f }
    public func setClock(_ f: @escaping @Sendable () -> Int64) { clock = f }

    public func start() async throws {
        guard !running, !starting, draining == 0 else { return }
        starting = true
        defer { starting = false; stateChanged() }
        stop()
        let generation = self.generation
        while selecting { await withCheckedContinuation { stateWaiters.append($0) } }
        for task in Array(active.values) { await task.value }
        guard generation == self.generation else { return }
        try await db.write { try AttachmentDownloads.resetActive($0) }
        guard generation == self.generation else { return }
        running = true
        await tick()
    }

    public func stop() {
        generation &+= 1
        running = false
        wake?.cancel()
        for t in active.values { t.cancel() }
    }

    public func stopAndWait() async {
        draining += 1
        defer { draining -= 1 }
        stop()
        // Pending startup/selection writes must finish before a replacement can use the DB.
        while starting || selecting { await withCheckedContinuation { stateWaiters.append($0) } }
        let tasks = Array(active.values)
        for task in tasks { await task.value }
    }

    func stateChanged() {
        let waiters = stateWaiters
        stateWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// `updateVisibleTimelineMessages`: these messages' jobs run first.
    public func setVisible(_ ids: [String]) async {
        visibleMessages = ids
        await tick()
    }

    /// A manual download ("Download" in the timeline): queues these attachments whatever the
    /// auto-download settings, and starts them if there is room.
    public func requestDownload(_ locations: [MessageAttachments.Location]) async throws {
        try await db.write { db in for loc in locations { try MessageStore.queueDownload(db, loc) } }
        await tick()
    }

    /// `cancelAttachmentDownload`: the message's downloads stop (running ones are cancelled),
    /// leave the queue, and its attachments are no longer pending (they can be started again).
    public func cancelDownloads(messageId: String) async throws {
        for (id, task) in active where id.hasPrefix(messageId + "|") { task.cancel() }
        try await db.write { db in
            try db.execute(sql: "DELETE FROM attachment_downloads WHERE messageId = ?", arguments: [messageId])
            guard let row = try Row.fetchOne(db, sql: "SELECT conversationId, sent_at, received_at, type FROM messages WHERE id = ?", arguments: [messageId])
            else { return }
            for (loc, a) in try MessageAttachments.fetch(db, messageId: messageId) where a.pending == true && !a.isDownloaded {
                var a = a
                a.pending = false
                try MessageAttachments.upsert(db, loc, conversationId: row["conversationId"], sentAt: row["sent_at"], receivedAt: row["received_at"],
                                              messageType: row["type"] ?? "incoming", a)
            }
        }
        onUpdate?(messageId)
    }

    /// Queues a job (and runs it if there is room).
    public func add(_ job: AttachmentDownloadJob) async throws {
        try await db.write { try AttachmentDownloads.add($0, job) }
        await tick()
    }

    /// Starts as many jobs as there is room for; schedules a wake-up for the next retry.
    public func tick() async {
        guard running else { return }
        guard !selecting else { tickRequested = true; return }
        selecting = true
        defer {
            selecting = false
            stateChanged()
            if tickRequested {
                tickRequested = false
                Task { [weak self] in await self?.tick() }
            }
        }
        let generation = self.generation
        let room = Self.maxConcurrentJobs - active.count
        guard room > 0 else { return }
        let now = clock(), prioritize = visibleMessages
        var used = DownloadBudget.empty
        for cost in reservations.values {
            guard let next = used.adding(cost) else { return }
            used = next
        }
        let budget = used
        let (jobs, deferred) = (try? await db.write { db -> ([AttachmentDownloadJob], Bool) in
            let candidates = try AttachmentDownloads.next(db, limit: room, prioritize: prioritize, now: now)
            let jobs = budget.admitted(candidates)
            for j in jobs { try AttachmentDownloads.setActive(db, j, true) }
            return (jobs, jobs.count < candidates.count)
        }) ?? ([], false)
        guard running, generation == self.generation else {
            try? await db.write { db in
                for job in jobs { try AttachmentDownloads.setActive(db, job, false) }
            }
            return
        }
        for job in jobs {
            // A durable job key can be requeued while its old task is still running. Track
            // every physical run independently so completion cannot forget a replacement.
            let id = "\(job.messageId)|\(job.attachmentType.rawValue)|\(job.signature)|\(UUID().uuidString)"
            reservations[id] = .charge(job)
            active[id] = Task { [weak self] in
                await self?.run(job)
                await self?.finished(id)
            }
        }
        if jobs.isEmpty && !deferred { await scheduleWake() }
    }

    func finished(_ id: String) async {
        active[id] = nil
        reservations[id] = nil
        await tick()
    }

    func scheduleWake() async {
        wake?.cancel()
        let generation = self.generation
        let next = try? await db.read { try Int64.fetchOne($0, sql: "SELECT MIN(retryAfter) FROM attachment_downloads WHERE active = 0 AND retryAfter IS NOT NULL") }
        guard running, generation == self.generation else { return }
        guard let next = next ?? nil else { return }
        let delay = max(0, next - clock())
        wake = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delay))
            if !Task.isCancelled { await self?.tick() }
        }
    }

    func run(_ job: AttachmentDownloadJob) async {
        let now = clock()
        var unpublished: MessageAttachment?
        do {
            let updated = try await download(job)
            unpublished = updated
            try Task.checkCancellation()
            await beforePublication?()
            let store = store
            let current = try await db.write { db in
                try Task.checkCancellation()
                let replacedCurrent = try Self.replace(db, job: job) { _ in updated }
                // A long-message attachment is the whole body (`addAttachmentToMessage`).
                if job.attachmentType == .longMessage, replacedCurrent, let text = try store.plaintext(of: updated) {
                    try MessageStore.applyLongBody(db, messageId: job.messageId, text)
                }
                try Self.finish(db, job: job)
                return replacedCurrent
            }
            // An edit-history row might still own these files even if no
            // current row changed. Check references before removing anything.
            if !current { await discardUnpublished(updated, original: job.attachment) }
            onUpdate?(job.messageId)
        } catch {
            if let unpublished { await discardUnpublished(unpublished, original: job.attachment) }
            if Task.isCancelled || error is CancellationError { return }
            let permanent: Bool
            switch error {
            case AttachmentDownloadError.tooBig, AttachmentDownloadError.missingPointer, AttachmentDownloadError.permanent: permanent = true
            case HTTPError.status(let s, _) where s == 403 || s == 404: permanent = true
            case is AttachmentError: permanent = true
            default: permanent = job.attempts + 1 >= Self.maxAttempts
            }
            try? await db.write { db in
                if permanent {
                    try Self.replace(db, job: job) { a in
                        var a = a
                        a.pending = false
                        if case AttachmentDownloadError.tooBig = error { a.wasTooBig = true } else { a.error = true }
                        return a
                    }
                    try Self.finish(db, job: job)
                } else {
                    try AttachmentDownloads.retryLater(db, job, now: now)
                }
            }
            if permanent { onUpdate?(job.messageId) }
        }
    }

    private static func newPaths(_ result: MessageAttachment, original: MessageAttachment) -> Set<String> {
        let paths = Set([result.path, result.thumbnail?.path, result.screenshot?.path].compactMap { $0 })
        return paths.subtracting([original.path, original.thumbnail?.path, original.screenshot?.path].compactMap { $0 })
    }

    /// Cleanup is joined by the worker but must run even when the worker
    /// itself was cancelled. A failed cleanup stays queued for maintenance.
    private func discardUnpublished(_ result: MessageAttachment, original: MessageAttachment) async {
        let paths = Self.newPaths(result, original: original)
        guard !paths.isEmpty else { return }
        _ = await Task { [db, store] in
            try? await db.write { db in
                for path in paths {
                    try db.execute(sql: "INSERT OR IGNORE INTO serein_pendingFileDeletes(path) VALUES (?)", arguments: [path])
                }
                _ = try store.deletePendingFiles(db)
            }
        }.value
    }

    /// A signature can also name pending references with different authenticated inputs.
    /// After completing this source, enqueue the next source rather than stranding it. An old
    /// lease must not touch a replacement job, including its active flag and retry accounting.
    static func finish(_ db: Database, job: AttachmentDownloadJob) throws {
        if let lease = job.leaseId {
            guard try String.fetchOne(db, sql: "SELECT leaseId FROM attachment_downloads WHERE messageId = ? AND attachmentType = ? AND attachmentSignature = ?",
                                      arguments: AttachmentDownloads.key(job)) == lease else { return }
        }
        try AttachmentDownloads.remove(db, job)
        guard let row = try Row.fetchOne(db, sql: "SELECT received_at, sent_at FROM messages WHERE id = ? AND COALESCE(json ->> '$.isErased', 0) = 0 AND (expiresAt IS NULL OR expiresAt > ?)",
                                        arguments: [job.messageId, MessageStore.now()]) else { return }
        if let (_, next) = try MessageAttachments.fetch(db, messageId: job.messageId).first(where: {
            $0.0.type == job.attachmentType && $0.1.signature == job.signature && $0.1.pending == true && !$0.1.isDownloaded
        }) {
            try AttachmentDownloads.add(db, .init(messageId: job.messageId, attachmentType: job.attachmentType, signature: job.signature,
                                                  receivedAt: row["received_at"], sentAt: row["sent_at"], attachment: next))
        }
    }

    /// Finds the job's attachment on its message (by type and signature) and rewrites it.
    /// Returns whether it rewrote one of the message's current (not edit history) attachments.
    @discardableResult
    static func replace(_ db: Database, job: AttachmentDownloadJob, _ change: (MessageAttachment) -> MessageAttachment) throws -> Bool {
        if let lease = job.leaseId {
            guard try String.fetchOne(db, sql: "SELECT leaseId FROM attachment_downloads WHERE messageId = ? AND attachmentType = ? AND attachmentSignature = ?",
                                      arguments: AttachmentDownloads.key(job)) == lease else { return false }
        }
        guard let row = try Row.fetchOne(db, sql: "SELECT conversationId, sent_at, received_at, type FROM messages WHERE id = ? AND COALESCE(json ->> '$.isErased', 0) = 0 AND (expiresAt IS NULL OR expiresAt > ?)", arguments: [job.messageId, MessageStore.now()])
        else { return false }
        var replacedCurrent = false
        for (loc, a) in try MessageAttachments.fetch(db, messageId: job.messageId) where loc.type == job.attachmentType && a.signature == job.signature {
            // Match all download/authentication inputs, not presentation metadata. One job
            // may serve duplicate pointers with different filenames, captions or flags.
            guard a.hasSameDownloadSource(as: job.attachment), a.pending == true, !a.isDownloaded else { continue }
            try MessageAttachments.upsert(db, loc, conversationId: row["conversationId"], sentAt: row["sent_at"], receivedAt: row["received_at"],
                                          messageType: row["type"] ?? "incoming", a.applyingDownloadResult(change(a)))
            if loc.editHistoryIndex == -1 { replacedCurrent = true }
        }
        return replacedCurrent
    }

    /// `downloadAttachment` + `decryptAndReencryptLocally` (+ a thumbnail for images, a screenshot for videos).
    func download(_ job: AttachmentDownloadJob) async throws -> MessageAttachment {
        var a = job.attachment
        guard let keyB64 = a.key, let keys = Data(base64Encoded: keyB64) else { throw AttachmentDownloadError.missingPointer }
        let maxSize = try await db.read { try AttachmentPolicy.maximumIncomingSize($0) }
        guard a.size <= maxSize else { throw AttachmentDownloadError.tooBig(a.size) }
        // A sticker's ciphertext is at most 1 MiB (8.37 `isAttachmentTooLarge`, standard tier).
        if job.attachmentType == .sticker, Stickers.isTooLarge(plaintextSize: a.size) { throw AttachmentDownloadError.tooBig(a.size) }
        let blob = try await fetch(a, maxBytes: job.ciphertextSize + 64 << 10)
        let integrity: AttachmentIntegrity
        if let d = a.digest.flatMap({ Data(base64Encoded: $0) }) { integrity = .encrypted(digest: d) }
        else if let h = a.plaintextHash.flatMap(Data.init(hex:)) { integrity = .plaintext(hash: h) }
        else { throw AttachmentError.missingDigest }
        let local = try AttachmentCipher.reencryptLocally(blob, keys: keys, size: a.size, integrity: integrity,
                                                          incrementalMac: a.incrementalMac.flatMap { Data(base64Encoded: $0) }, chunkSize: a.chunkSize)
        a.path = try store.write(local.blob)
        var prepared = false
        defer {
            // An error making an auxiliary image can precede publication.
            // These fresh names have never been offered to a database writer.
            if !prepared {
                for path in Self.newPaths(a, original: job.attachment) { try? store.delete(path) }
            }
        }
        a.localKey = local.localKey.base64EncodedString()
        a.version = 2
        a.plaintextHash = local.plaintextHash
        a.pending = false
        a.error = nil
        if AttachmentPolicy.isImage(a.contentType), let media, let plaintext = try? store.plaintext(of: a) {
            if let t = try? await media.thumbnail(plaintext, size: MediaConstants.thumbnailSize).validated(size: MediaConstants.thumbnailSize) {
                let stored = try store.storeLocally(t.png)
                a.thumbnail = .init(path: stored.path, localKey: stored.localKey.base64EncodedString(), size: t.png.count, contentType: t.contentType,
                                    width: t.width, height: t.height)
            }
            if a.width == nil || a.blurHash == nil, let info = try? await media.imageInfo(plaintext).validated() {
                a.width = a.width ?? info.width
                a.height = a.height ?? info.height
                a.blurHash = a.blurHash ?? info.blurHash
            }
        }
        // captureDimensionsAndScreenshot
        if AttachmentPolicy.isVideo(a.contentType), a.screenshot == nil, let media, let plaintext = try? store.plaintext(of: a) {
            try await VideoAttachments.addScreenshot(&a, data: plaintext, media: media, store: store)
        }
        prepared = true
        return a
    }
}

extension AttachmentDownloadManager {
    /// upstream downloadAttachment: from the media tier when the account has it and the
    /// attachment is there, else (or when that fails) from the transit tier. Either way the
    /// bytes are the attachment as sent, checked by the caller.
    func fetch(_ a: MessageAttachment, maxBytes: Int) async throws -> Data {
        if let mediaTier, BackupMediaTier.canDownload(a), (try? await db.read({ try BackupMediaTier.isEnabled($0) })) == true {
            do {
                return try await mediaTier.download(a, maxBytes: maxBytes)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard a.cdnKey != nil else { throw error }
                SignalClient.diagnose("attachment not on the media tier, trying the transit tier: \(String(describing: error).prefix(80))")
            }
        }
        guard let cdnKey = a.cdnKey else { throw AttachmentDownloadError.missingPointer }
        let base = endpoints.cdnURLs[a.cdnNumber ?? 0] ?? endpoints.cdnURLs[0]!
        var client = http
        client.maxResponseBytes = maxBytes
        return try await client.send("GET", try base.cdnAttachment(cdnKey)).body
    }
}

extension Data {
    init?(hex: String) {
        guard hex.count % 2 == 0 else { return nil }
        var out = Data(capacity: hex.count / 2)
        var it = hex.makeIterator()
        while let a = it.next(), let b = it.next() {
            guard let hi = a.hexDigitValue, let lo = b.hexDigitValue else { return nil }
            out.append(UInt8(hi << 4 | lo))
        }
        self = out
    }
}
