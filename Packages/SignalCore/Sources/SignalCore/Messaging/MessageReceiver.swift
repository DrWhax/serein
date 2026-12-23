// Receive pipeline (port of Desktop MessageReceiver.preload.ts, Phase 2a scope).
//
//   envelope ─► cache in `unprocessed` (commit) ─► ack ─► one write transaction {
//       unseal (sealed sender, certificate checked against the trust roots)
//       decrypt (1:1 whisper / prekey, sender-key, plaintext)
//       unpad, parse Content, dispatch + persist
//       queue follow-up jobs (delivery receipt, resend, contact sync, storage fetch)
//       delete the `unprocessed` row
//   } ─► wake the job queue, emit events
//
// Any failure rolls the transaction back, so session/sender-key state never advances
// without the decrypted result being stored (Desktop's withZone semantics).

import Foundation
import Synchronization
import GRDB
import LibSignalClient
import MessageParsing
import SignalProtos

public enum ReceiveError: Error, Equatable {
    case invalidEnvelope(String)
    case invalidSenderCertificate
    case invalidPadding
    case fromSelf
    case unsupported(String)
}

/// Takes exclusive ownership of the callback before crossing queues. Access is serialized.
final class ServerAck: Sendable {
    private let callback: Mutex<() throws -> Void>
    init(send: sending @escaping () throws -> Void) { callback = Mutex(send) }
    func send() throws { try callback.withLock { try $0() } }
}

public final class MessageReceiver: ChatConnectionListener, @unchecked Sendable {
    let account: Account
    let database: SignalDatabase
    let trustRoots: [PublicKey]
    let aciStore: ProtocolStore
    let pniStore: ProtocolStore?
    let queue = DispatchQueue(label: "org.signalsafe.MessageReceiver")
    // One receiver belongs to one link. Serial callbacks admitted before
    // retirement drain before the account partition can be reused.
    private let lifetime = Mutex<(closed: Bool, refresh: Task<Void, Never>?)>((false, nil))
    var isRetired: Bool { lifetime.withLock { $0.closed } }

    func stopAndWait() async {
        let refresh = lifetime.withLock { state in
            state.closed = true
            return state.refresh
        }
        refresh?.cancel()
        await refresh?.value
        await withCheckedContinuation { done in
            queue.async {
                self.continuation.finish()
                done.resume()
            }
        }
    }
    /// Follow-up jobs are inserted in the receive transaction; the queue is woken after commit.
    let jobs: JobQueue?

    public let events: AsyncStream<ReceiveEvent>
    let continuation: AsyncStream<ReceiveEvent>.Continuation
    /// How often a resend was requested per sender.device:timestamp (upstream retryRecord).
    let retryRequests = Mutex<[String: Int]>([:])
    /// Decrypted content is parsed outside this process (SignalMessageParser.xpc in the app).
    let parser: any StructuredMessageParser
    /// The wait before cached envelopes are tried again after the parser was unavailable.
    let parserRetry = Mutex<Double>(0)
    /// The wait before the next envelope the parser timed out on is tried again, and whether that
    /// try is due already.
    let timeoutRetry = Mutex<(wait: Double, scheduled: Bool)>((0, false))
    /// Brings a group up to date before one of its messages is judged (upstream
    /// `maybeUpdateGroup`); without one, group messages are judged on the stored state alone.
    let groupRefresher: GroupRefresher?
    /// True while a group refresh runs: envelopes arriving meanwhile wait in `unprocessed` and
    /// are processed in order after it, as upstream's queue waits for the update.
    let groupPause = Mutex(false)
    /// The wait before an envelope whose group could not be refreshed is tried again, and the
    /// envelopes waiting for that.
    let groupRetry = Mutex<Double>(0)
    let deferred = Mutex<Set<String>>([])
    /// Runs the work for that envelope (its id) on `queue` after the wait, in seconds. Replaced in tests.
    let afterWait: (@Sendable (String, Double, @escaping @Sendable () -> Void) -> Void)?

    public convenience init(account: Account, database: SignalDatabase, trustRoots: [PublicKey], parser: any StructuredMessageParser, jobs: JobQueue? = nil,
                groupRefresher: GroupRefresher? = nil) {
        self.init(account: account, database: database, trustRoots: trustRoots, parser: parser, jobs: jobs, groupRefresher: groupRefresher, afterWait: nil)
    }

    init(account: Account, database: SignalDatabase, trustRoots: [PublicKey], parser: any StructuredMessageParser, jobs: JobQueue?,
         groupRefresher: GroupRefresher?, afterWait: (@Sendable (String, Double, @escaping @Sendable () -> Void) -> Void)?) {
        self.afterWait = afterWait
        self.account = account
        self.parser = parser
        self.jobs = jobs
        self.groupRefresher = groupRefresher
        self.database = database
        self.trustRoots = trustRoots
        aciStore = account.aciStore()
        pniStore = account.pniStore()
        (events, continuation) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
    }

    func emit(_ e: ReceiveEvent) {
        if !isRetired { continuation.yield(e) }
    }

    // MARK: ChatConnectionListener

    public func chatConnection(_ chat: AuthenticatedChatConnection, didReceiveIncomingMessage envelope: Data, serverDeliveryTimestamp: UInt64,
                               sendAck: sending @escaping () throws -> Void) {
        let ack = ServerAck(send: sendAck)
        queue.async { self.handleIncoming(envelope, serverDeliveryTimestamp: serverDeliveryTimestamp, sendAck: ack.send) }
    }

    public func chatConnectionDidReceiveQueueEmpty(_ chat: AuthenticatedChatConnection) {
        queue.async { self.emit(.queueEmpty) }
    }

    public func connectionWasInterrupted(_ service: AuthenticatedChatConnection, error: Error?) {}

    /// The server's alerts on connecting (`onReceivedAlerts` → `handleServerAlerts`).
    public func chatConnection(_ chat: AuthenticatedChatConnection, didReceiveAlerts alerts: [String]) {
        let parsed = ServerAlerts.parse(alerts)
        queue.async {
            guard !self.isRetired else { return }
            try? self.database.pool.write { try ServerAlerts.received($0, parsed, now: MessageStore.now()) }
        }
    }

    /// Processes envelopes cached by a previous run: one that ended between ack and commit, or while
    /// they waited for the parser or their group. The server does not send them again.
    public func processCached() {
        queue.async { self.processCachedNow() }
    }

    /// On `queue`: the cached envelopes in arrival order, until one waits for its group's
    /// refresh. `refreshed` is the envelope whose group was just refreshed.
    func processCachedNow(refreshed: String? = nil) {
        guard !isRetired else { return }
        guard !groupPause.withLock({ $0 }) else { return }
        let waiting = deferred.withLock { $0 }
        let rows = (try? database.pool.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM unprocessed ORDER BY receivedAtCounter")
        }) ?? []
        if rows.contains(where: Self.timedOut) { retryTimedOutLater() }
        for row in rows {
            let id: String = row["id"]
            if waiting.contains(id) || Self.timedOut(row) && id != refreshed { continue }
            if processAgain(row, groupRefreshed: id == refreshed) { return }
        }
    }

    /// How often in a row the app may end while it processes an envelope before that envelope is set
    /// aside: one that crashes the app must not do so at every start.
    static let unfinishedLimit = 3

    /// `process` for a cached envelope, counted as unfinished until it returns.
    func processAgain(_ row: Row, groupRefreshed: Bool = false) -> Bool {
        let id: String = row["id"]
        guard (row["unfinished"] as Int) < Self.unfinishedLimit else { return false }
        func mark(_ change: String) {
            try? database.pool.write { try $0.execute(sql: "UPDATE unprocessed SET unfinished = \(change) WHERE id = ?", arguments: [id]) }
        }
        mark("unfinished + 1")
        defer { mark("0") }
        return process(id: id, envelope: Self.envelope(from: row), groupRefreshed: groupRefreshed)
    }

    static func timedOut(_ row: Row) -> Bool { (row["parserTimeouts"] as Int) > 0 }

    /// The parser did not finish an envelope in time. It stays cached and is tried again, without
    /// end, as its sender's message may be a good one that met a busy Mac. Bytes made to hang the
    /// parser hold up `queue` for a whole deadline each time, so however many such envelopes there
    /// are, they share one try per wait, which doubles (1 s up to ten minutes) until one gets
    /// through. Everything else goes on meanwhile.
    func retryTimedOutLater() {
        let wait = timeoutRetry.withLock { r -> Double? in
            guard !r.scheduled else { return nil }
            r = (min(600, max(1, r.wait * 2)), true)
            return r.wait
        }
        guard let wait else { return }
        let again: @Sendable () -> Void = { [weak self] in self?.retryTimedOut() }
        if let afterWait { afterWait("parser", wait, again) } else { queue.asyncAfter(deadline: .now() + wait, execute: again) }
    }

    /// On `queue`: one more try, for the envelope with the fewest so far (the oldest of those).
    func retryTimedOut() {
        guard !isRetired else { return }
        timeoutRetry.withLock { $0.scheduled = false }
        let next = "SELECT * FROM unprocessed WHERE parserTimeouts > 0 AND unfinished < \(Self.unfinishedLimit) ORDER BY parserTimeouts, receivedAtCounter LIMIT 1"
        func fetch(_ sql: String, _ arguments: StatementArguments = []) -> Row? {
            (try? database.pool.read { try Row.fetchOne($0, sql: sql, arguments: arguments) }) ?? nil
        }
        // Not during a group's refresh: what is cached is processed after it.
        if !groupPause.withLock({ $0 }) {
            guard let row = fetch(next) else { return }
            _ = processAgain(row)
            let after = fetch("SELECT * FROM unprocessed WHERE id = ?", [row["id"] as String])
            if !(after.map(Self.timedOut) ?? false) { timeoutRetry.withLock { $0.wait = 0 } }
        }
        if fetch(next) != nil { retryTimedOutLater() }
    }

    // MARK: pipeline

    func handleIncoming(_ bytes: Data, serverDeliveryTimestamp: UInt64, sendAck: @escaping () throws -> Void) {
        guard !isRetired else { return }
        let envelope: Signalservice_Envelope
        do {
            guard bytes.count <= MessageParserLimits.maxInputBytes else { throw ReceiveError.invalidEnvelope("envelope too large") }
            envelope = try Signalservice_Envelope(serializedBytes: bytes)
            try InboundTimestamps.validate(envelope)
        } catch {
            try? sendAck()   // unparseable: never deliverable
            emit(.failed(serverGuid: "", reason: "envelope: \(error)"))
            return
        }
        let id: String
        do {
            id = try database.pool.write { db in try self.cache(envelope, db) }
        } catch {
            // Not acked: the server redelivers it on the next connection.
            emit(.failed(serverGuid: envelope.serverGuid, reason: "cache: \(error)"))
            return
        }
        try? sendAck()
        // A group refresh is running: this one is processed after it, in order.
        if groupPause.withLock({ $0 }) { return }
        process(id: id, envelope: envelope)
    }

    /// Returns true when the envelope waits for its group's refresh (processing pauses).
    @discardableResult
    func process(id: String, envelope: Signalservice_Envelope, groupRefreshed: Bool = false) -> Bool {
        guard !isRetired else { return false }
        do {
            let events = try Self.consume(database.pool, id: id) { db, attempts in
                try self.decryptAndDispatch(envelope, db, groupRefreshed: groupRefreshed || attempts > Self.groupRefreshAttempts)
            }
            guard let events else { return false }
            jobs?.poke()
            parserRetry.withLock { $0 = 0 }
            events.forEach(emit)
        } catch let needed as GroupRefreshNeeded {
            // Decrypted, but its group is unknown or behind the message: the transaction rolled
            // back, the group is refreshed, and the envelope is processed again after that.
            // (The parser did finish it.)
            try? database.pool.write { try $0.execute(sql: "UPDATE unprocessed SET parserTimeouts = 0 WHERE id = ?", arguments: [id]) }
            refreshGroup(needed, heldId: id)
            return true
        } catch MessageParserError.unavailable(let why) {
            // Decrypted, but the parser could not be reached: the transaction rolled back, so the
            // envelope stays cached as it came and is decrypted and parsed again shortly.
            emit(.failed(serverGuid: envelope.serverGuid, reason: "kept for later: message parser unavailable: \(why)"))
            retryCachedLater()
        } catch MessageParserError.timedOut {
            // Likewise, but at the back of the queue (retryTimedOutLater).
            try? database.pool.write { try $0.execute(sql: "UPDATE unprocessed SET parserTimeouts = parserTimeouts + 1 WHERE id = ?", arguments: [id]) }
            emit(.failed(serverGuid: envelope.serverGuid, reason: "kept for later: message parser timed out"))
            retryTimedOutLater()
        } catch {
            // The transaction rolled back: no session, pre-key or identity change of a failed
            // decryption is kept. What follows is upstream's DecryptionErrorEvent handling.
            try? database.pool.write { db in
                try db.execute(sql: "DELETE FROM unprocessed WHERE id = ?", arguments: [id])
                // Bytes that are no message at all cannot even be asked for again; they still go.
                if let failure = error as? DecryptionFailure { try? self.requestResend(db, failure, envelope: envelope) }
            }
            jobs?.poke()
            emit(.failed(serverGuid: envelope.serverGuid, reason: "\((error as? DecryptionFailure)?.underlying ?? error)"))
        }
        return false
    }

    /// Membership, the message, its jobs and consumption of the envelope
    /// share one writer. There is no suspension point in the closure.
    static func consume(_ pool: DatabasePool, id: String,
                        dispatch: (Database, Int) throws -> [ReceiveEvent]) throws -> [ReceiveEvent]? {
        try pool.write { db in
            guard let attempts = try Int.fetchOne(db, sql: "SELECT attempts FROM unprocessed WHERE id = ?", arguments: [id]) else { return nil }
            let events = try dispatch(db, attempts)
            try db.execute(sql: "DELETE FROM unprocessed WHERE id = ?", arguments: [id])
            return events
        }
    }

    /// How often an envelope's group refresh may fail (the group server unreachable) before the
    /// envelope is judged on the stored group state instead.
    static let groupRefreshAttempts = 4

    /// Pauses processing, refreshes the group, then processes the cached envelopes in order:
    /// the held one first, judged on the refreshed state. When the group server could not be
    /// asked, everything else goes on and the held envelope is tried again after a wait.
    func refreshGroup(_ needed: GroupRefreshNeeded, heldId: String) {
        guard let groupRefresher else { return }
        lifetime.withLock { state in
            guard !state.closed else { return }
            groupPause.withLock { $0 = true }
            state.refresh = Task {
                let outcome = await groupRefresher(needed.masterKey, needed.revision, needed.groupChange, needed.timestamp, needed.deleteData)
                self.queue.async { self.finishRefresh(outcome, heldId: heldId) }
            }
        }
    }

    private func finishRefresh(_ outcome: GroupRefreshOutcome, heldId: String) {
        guard !isRetired else { return }
        if outcome == .retry {
            try? self.database.pool.write { db in
                try db.execute(sql: "UPDATE unprocessed SET attempts = attempts + 1 WHERE id = ?", arguments: [heldId])
            }
            let wait = self.groupRetry.withLock { w -> Double in
                w = min(60, max(1, w * 2))
                return w
            }
            self.deferred.withLock { _ = $0.insert(heldId) }
            let again: @Sendable () -> Void = {
                self.deferred.withLock { _ = $0.remove(heldId) }
                self.processCachedNow()
            }
            if let afterWait = self.afterWait { afterWait(heldId, wait, again) } else {
                self.queue.asyncAfter(deadline: .now() + wait, execute: again)
            }
        } else {
            self.groupRetry.withLock { $0 = 0 }
        }
        self.groupPause.withLock { $0 = false }
        self.processCachedNow(refreshed: outcome == .done ? heldId : nil)
    }

    /// `MessageReceiver.#decrypt`'s catch and `handleRetry.onDecryptionError`: ask the sender
    /// to send it again, unless the message was a duplicate, the sender is blocked or not an
    /// ACI, it came to our PNI, or we have already asked `retryLimit` times for this message.
    func requestResend(_ db: Database, _ f: DecryptionFailure, envelope e: Signalservice_Envelope) throws {
        if case SignalError.duplicatedMessage = f.underlying { return }
        guard !f.toPni, !f.sender.hasPrefix("PNI:"), f.sender != account.aci || f.senderDevice != account.deviceId else { return }
        if try BlockedList.contains(db, contact: f.sender) { return }
        let key = "\(f.sender).\(f.senderDevice):\(e.clientTimestamp)"
        let attempts = retryRequests.withLock { counts -> Int in
            counts[key, default: 0] += 1
            return counts[key] ?? 1
        }
        guard attempts <= Self.retryLimit else { return }
        let message = try DecryptionErrorMessage(originalMessageBytes: f.ciphertext, type: f.type, timestamp: e.clientTimestamp,
                                                 originalSenderDeviceId: f.senderDevice)
        // Our own other devices are asked without a notice (upstream: Resendable when from us).
        let hint = f.contentHint ?? (f.sender == account.aci ? .resendable : .default)
        try JobQueue.insert(db, queueType: ConversationJob.queueType,
                            payload: ConversationJob.resendRequest(sender: f.sender, device: f.senderDevice, timestamp: e.clientTimestamp,
                                                                   plaintext: PlaintextContent(message).serialize(), contentHint: hint.rawValue,
                                                                   groupId: f.groupId, receivedAt: MessageStore.now(),
                                                                   receivedAtCounter: try MessageStore.nextReceivedAt(db)))
    }

    /// Upstream RETRY_LIMIT.
    static let retryLimit = 5

    // MARK: unprocessed cache

    func cache(_ e: Signalservice_Envelope, _ db: Database) throws -> String {
        try InboundTimestamps.validate(e)
        let id = UUID().uuidString.lowercased()
        let counter = try MessageStore.nextReceivedAt(db)
        try db.execute(
            sql: """
                INSERT INTO unprocessed (id, type, timestamp, attempts, receivedAtCounter, urgent, story, serverGuid, serverTimestamp,
                    isEncrypted, content, messageAgeSec, destinationServiceId, sourceServiceId, sourceDevice, receivedAtDate)
                VALUES (?, ?, ?, 1, ?, ?, ?, ?, ?, 1, ?, 0, ?, ?, ?, ?)
                """,
            arguments: [id, e.type.rawValue, Int64(e.clientTimestamp), counter, e.hasUrgent ? e.urgent : true, e.story, e.serverGuid,
                        Int64(e.serverTimestamp), e.content, Self.destination(e) ?? account.aci, Self.source(e), e.hasSourceDeviceID ? Int(e.sourceDeviceID) : nil,
                        MessageStore.now()])
        return id
    }

    static func envelope(from row: Row) -> Signalservice_Envelope {
        var e = Signalservice_Envelope()
        e.type = Signalservice_Envelope.TypeEnum(rawValue: row["type"]) ?? .unknown
        e.clientTimestamp = UInt64(row["timestamp"] as Int64)
        e.serverGuid = row["serverGuid"]
        e.serverTimestamp = UInt64(row["serverTimestamp"] as Int64)
        e.content = row["content"]
        e.destinationServiceID = row["destinationServiceId"]
        if let s: String = row["sourceServiceId"] { e.sourceServiceID = s }
        if let d: Int = row["sourceDevice"] { e.sourceDeviceID = UInt32(d) }
        e.urgent = row["urgent"]
        e.story = row["story"]
        return e
    }

    static func serviceIdString(binary: Data?, string: String?) -> String? {
        if let b = binary, !b.isEmpty, let s = try? ServiceId.parseFrom(serviceIdBinary: b) { return s.serviceIdString }
        if let s = string, !s.isEmpty, let id = try? ServiceId.parseFrom(serviceIdString: s) { return id.serviceIdString }
        return nil
    }
    static func source(_ e: Signalservice_Envelope) -> String? {
        serviceIdString(binary: e.hasSourceServiceIDBinary ? e.sourceServiceIDBinary : nil, string: e.hasSourceServiceID ? e.sourceServiceID : nil)
    }
    static func destination(_ e: Signalservice_Envelope) -> String? {
        serviceIdString(binary: e.hasDestinationServiceIDBinary ? e.destinationServiceIDBinary : nil,
                        string: e.hasDestinationServiceID ? e.destinationServiceID : nil)
    }

    // MARK: decrypt

    struct Decrypted {
        var sender: String
        var senderDevice: UInt32
        var content: Signalservice_Content
        var sealed: Bool
        var groupId: Data?
        /// False for PlaintextContent: nothing vouches for it but the envelope, so only a
        /// DecryptionErrorMessage is accepted from it.
        var wasEncrypted = true
    }

    /// A message from a known sender that could not be decrypted (upstream DecryptionErrorEvent).
    struct DecryptionFailure: Error {
        var sender: String
        var senderDevice: UInt32
        var ciphertext: Data
        var type: CiphertextMessage.MessageType
        var contentHint: ContentHint?
        var groupId: Data?
        var toPni: Bool
        var underlying: Error
    }

    func decryptAndDispatch(_ e: Signalservice_Envelope, _ db: Database, groupRefreshed: Bool = false) throws -> [ReceiveEvent] {
        if e.type == .serverDeliveryReceipt { return [.serverDeliveryReceipt(timestamp: e.clientTimestamp)] }
        let decrypted = try decrypt(e, db)
        return try dispatch(decrypted, envelope: e, db, groupRefreshed: groupRefreshed)
    }

    func decrypt(_ e: Signalservice_Envelope, _ db: Database) throws -> Decrypted {
        let ctx = DatabaseStoreContext(db)
        let destination = Self.destination(e) ?? account.aci
        let store: ProtocolStore
        if let pniStore, destination == pniStore.ourServiceId { store = pniStore } else if destination == account.aci { store = aciStore } else {
            throw ReceiveError.invalidEnvelope("destination \(destination)")
        }
        let toPni = store.ourServiceId != account.aci
        let local = try ProtocolAddress(name: store.ourServiceId, deviceId: account.deviceId)
        guard e.hasContent else { throw ReceiveError.invalidEnvelope("no content") }
        // Our PNI only ever receives the pre-key message that starts a session (upstream
        // unsealEnvelope / innerDecrypt): no sealed sender, no established-session traffic.
        if toPni && e.type != .prekeyMessage { throw ReceiveError.invalidEnvelope("type \(e.type.rawValue) on PNI") }

        switch e.type {
        case .unidentifiedSender:
            // `validateUnsealedEnvelope`: without a server timestamp the certificate's expiry
            // cannot be checked.
            guard e.serverTimestamp > 0 else { throw ReceiveError.invalidEnvelope("sealed sender without serverTimestamp") }
            let usmc = try UnidentifiedSenderMessageContent(message: e.content, identityStore: store, context: ctx)
            let certificate = usmc.senderCertificate
            // Upstream (8.39) drops a certificate whose sender is not an ACI.
            guard (try? Aci.parseFrom(serviceIdString: certificate.senderUuid)) != nil else {
                throw ReceiveError.invalidEnvelope("sender certificate without ACI")
            }
            let sender = certificate.senderUuid.lowercased()
            let device = certificate.deviceId
            if sender == account.aci, device == account.deviceId { throw ReceiveError.fromSelf }
            guard certificate.validate(trustRoots: trustRoots, time: e.serverTimestamp) else { throw ReceiveError.invalidSenderCertificate }
            let from = try ProtocolAddress(name: sender, deviceId: device)
            let plaintext: Data
            do {
                plaintext = try decryptInner(type: usmc.messageType, usmc.contents, from: from, local: local, store: store, ctx)
            } catch {
                throw DecryptionFailure(sender: sender, senderDevice: device, ciphertext: usmc.contents, type: usmc.messageType,
                                        contentHint: usmc.contentHint, groupId: usmc.groupId, toPni: toPni, underlying: error)
            }
            return Decrypted(sender: sender, senderDevice: device, content: try parseContent(plaintext, from: from), sealed: true, groupId: usmc.groupId,
                             wasEncrypted: usmc.messageType != .plaintext)
        case .doubleRatchet, .prekeyMessage, .plaintextContent:
            guard let sender = Self.source(e), e.hasSourceDeviceID else { throw ReceiveError.invalidEnvelope("missing source") }
            // Upstream drops unsealed envelopes whose source is a PNI.
            guard !sender.hasPrefix("PNI:") else { throw ReceiveError.invalidEnvelope("source is a PNI") }
            let from = try ProtocolAddress(name: sender, deviceId: e.sourceDeviceID)
            let type: CiphertextMessage.MessageType = e.type == .doubleRatchet ? .whisper : e.type == .prekeyMessage ? .preKey : .plaintext
            let plaintext: Data
            do {
                plaintext = try decryptInner(type: type, e.content, from: from, local: local, store: store, ctx)
            } catch {
                throw DecryptionFailure(sender: sender, senderDevice: e.sourceDeviceID, ciphertext: e.content, type: type, contentHint: nil,
                                        groupId: nil, toPni: toPni, underlying: error)
            }
            return Decrypted(sender: sender, senderDevice: e.sourceDeviceID, content: try parseContent(plaintext, from: from), sealed: false, groupId: nil,
                             wasEncrypted: type != .plaintext)
        default:
            throw ReceiveError.unsupported("envelope type \(e.type.rawValue)")
        }
    }

    func decryptInner(type: CiphertextMessage.MessageType, _ bytes: Data, from: ProtocolAddress, local: ProtocolAddress, store: ProtocolStore,
                      _ ctx: DatabaseStoreContext) throws -> Data {
        switch type {
        case .whisper:
            return try signalDecrypt(message: SignalMessage(bytes: bytes), from: from, to: local, sessionStore: store, identityStore: store, context: ctx)
        case .preKey:
            return try signalDecryptPreKey(message: PreKeySignalMessage(bytes: bytes), from: from, localAddress: local, sessionStore: store,
                                           identityStore: store, preKeyStore: store, signedPreKeyStore: store, kyberPreKeyStore: store, context: ctx)
        case .senderKey:
            return try groupDecrypt(bytes, from: from, store: store, context: ctx)
        case .plaintext:
            return try PlaintextContent(bytes: bytes).body
        default:
            throw ReceiveError.unsupported("ciphertext type \(type)")
        }
    }

    /// The decrypted content, parsed by the keyless parser for this sender's device alone.
    func parseContent(_ padded: Data, from: ProtocolAddress) throws -> Signalservice_Content {
        try parser.content(try Self.unpad(padded), source: "content:\(from.name).\(from.deviceId)")
    }

    /// The parser was unavailable: the cached envelopes are tried again after a wait that
    /// doubles each time (1 s up to a minute) until one gets through.
    func retryCachedLater() {
        let wait = parserRetry.withLock { w -> Double in
            w = min(60, max(1, w * 2))
            return w
        }
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in self?.processCached() }
    }

    /// Signal transport padding: plaintext ‖ 0x80 ‖ 0x00*.
    static func unpad(_ data: Data) throws -> Data {
        var end = data.endIndex
        while end > data.startIndex {
            let b = data[end - 1]
            if b == 0x80 { return data[data.startIndex..<(end - 1)] }
            guard b == 0 else { throw ReceiveError.invalidPadding }
            end -= 1
        }
        throw ReceiveError.invalidPadding
    }

    // MARK: dispatch

    static func acceptsLinkedSync(sender: String, device: UInt32, ourAci: String, localDevice: UInt32) -> Bool {
        Transitions.acceptsLinkedSync(sameDevice: device == localDevice, sameAccount: sender == ourAci)
    }

    /// - Parameter groupRefreshed: the message's group was refreshed for it already (or could
    ///   not be): it is judged on the stored group state, never held again.
    func dispatch(_ d: Decrypted, envelope e: Signalservice_Envelope, _ db: Database, groupRefreshed: Bool = false) throws -> [ReceiveEvent] {
        try InboundTimestamps.validate(e)
        try InboundTimestamps.validate(d.content)
        var events: [ReceiveEvent] = []
        let ctx = DatabaseStoreContext(db)
        let c = d.content
        // Unencrypted content is only ever a retry request (upstream: "dropping plaintext
        // envelope without decryption error message"). Anything else would let whoever
        // delivers envelopes write messages in a contact's name.
        if !d.wasEncrypted {
            guard case .decryptionErrorMessage(let bytes) = c.content, !bytes.isEmpty else {
                throw ReceiveError.invalidEnvelope("unencrypted content that is not a decryption error message")
            }
        }
        // A distribution message that fails to process is skipped and the rest of the content
        // goes through the checks below as usual (upstream 8.39 #decryptAndProcess).
        if c.hasSenderKeyDistributionMessage && !c.senderKeyDistributionMessage.isEmpty && d.wasEncrypted {
            do {
                let skdm = try SenderKeyDistributionMessage(bytes: c.senderKeyDistributionMessage)
                try processSenderKeyDistributionMessage(skdm, from: try ProtocolAddress(name: d.sender, deviceId: d.senderDevice), store: aciStore, context: ctx)
                events.append(.senderKeyDistribution(sender: d.sender, senderDevice: d.senderDevice, distributionId: skdm.distributionId))
            } catch {}
        }
        let fromOurDevice = d.sender == account.aci

        try Self.checkGroupContexts(c)
        // `story=true` lets an envelope in without our access key, so it may only carry a
        // story, a group story reply or a delete (upstream decryptEnvelope).
        if e.story {
            let data: Signalservice_DataMessage? = if case .dataMessage(let m) = c.content { m } else { nil }
            let isStory = if case .storyMessage = c.content { true } else { false }
            let isGroupStoryReply = data.map { $0.hasStoryContext && $0.hasGroupV2 } ?? false
            guard isStory || isGroupStoryReply || data?.hasDelete == true else {
                throw ReceiveError.invalidEnvelope("story=true on a message that is not a story send, group story reply or delete")
            }
        }
        // Stories and story replies: none while stories are off; 1:1 ones only from someone we
        // share our profile with (upstream #decryptAndProcess).
        if !fromOurDevice {
            let data: Signalservice_DataMessage? = if case .dataMessage(let m) = c.content { m } else { nil }
            let story: Signalservice_StoryMessage? = if case .storyMessage(let s) = c.content { s } else { nil }
            if story != nil || data?.hasStoryContext == true {
                if try InboundLimits.storiesDisabled(db) { return events }
                let isGroup = data?.hasGroupV2 == true || story?.hasGroup == true
                if !isGroup, try !InboundLimits.sharesProfile(db, sender: d.sender) { return events }
            }
        }
        // Nothing from a blocked sender is processed (the sender key above is, as upstream).
        if !fromOurDevice, try BlockedList.contains(db, contact: d.sender) { return events }

        switch c.content {
        case .dataMessage(let m):
            if fromOurDevice { throw ReceiveError.invalidEnvelope("DataMessage from our own account") }
            // `maybeUpdateTimestamp`: a message we asked to be resent takes the place in the
            // timeline where it first failed, unless the chat has been opened since.
            let placeholder = try RetryPlaceholders.take(db, conversationId: RetryPlaceholders.conversation(db, sender: d.sender, groupId: d.groupId),
                                                         sentAt: e.clientTimestamp)
            events += try handleDataMessage(m, d, e, db, groupRefreshed: groupRefreshed)
            if let placeholder, placeholder.wasOpened != true {
                try db.execute(sql: """
                    UPDATE messages SET received_at = ?, json = json_set(json, '$.received_at', ?, '$.received_at_ms', ?)
                    WHERE sourceServiceId = ? AND sent_at = ? AND type = 'incoming'
                    """, arguments: [placeholder.receivedAtCounter, placeholder.receivedAtCounter, placeholder.receivedAt, d.sender, Int64(e.clientTimestamp)])
            }
        case .syncMessage(let s):
            guard Self.acceptsLinkedSync(sender: d.sender, device: d.senderDevice, ourAci: account.aci, localDevice: account.deviceId)
            else { throw ReceiveError.invalidEnvelope("SyncMessage from \(d.sender)") }
            events += try handleSyncMessage(s, d, db)
        case .receiptMessage(let r):
            let kind: ReceiptKind = r.type == .read ? .read : r.type == .viewed ? .viewed : .delivery
            // Drop disabled receipts before looking up the sender or touching send state.
            var includeMessages = true, includeStories = true
            if kind != .delivery {
                includeMessages = try Items.get(db, "read-receipt-setting", as: Bool.self) ?? false
                includeStories = kind == .viewed
                    ? (try Items.get(db, "storyViewReceiptsEnabled", as: Bool.self) ?? includeMessages) : false
                guard includeMessages || includeStories else { return events }
            }
            let n = try MessageStore.applyReceipt(db, kind: kind, from: d.sender, timestamps: r.timestamp,
                                                  includeMessages: includeMessages, includeStories: includeStories)
            events.append(.receipt(kind: kind, sender: d.sender, timestamps: r.timestamp, updatedMessages: n))
        case .typingMessage(let t):
            // `onTyping`: not in a group we or the sender are not members of, a terminated one,
            // or a blocked one.
            if t.hasGroupID {
                guard let state = try GroupStore.find(db, groupId: t.groupID)?.state, state.isMember(account.aci), state.isMember(d.sender),
                      !state.terminated, try !BlockedList.groups.blockedAt(db, t.groupID.base64EncodedString()).blocked else { return events }
            }
            events.append(.typing(sender: d.sender, started: t.action == .started, timestamp: t.timestamp, groupId: t.hasGroupID ? t.groupID : nil))
        case .editMessage(let edit):
            guard edit.hasDataMessage else { throw ReceiveError.invalidEnvelope("EditMessage without dataMessage") }
            if InboundLimits.bodyTooLong(edit.dataMessage.body) { return events }
            let conversation: String
            if edit.dataMessage.hasGroupV2 && edit.dataMessage.groupV2.hasMasterKey {
                // An edit only finds its target in a group we have: none is created for it.
                guard edit.dataMessage.groupV2.masterKey.count == 32,
                      let stored = try GroupStore.find(db, groupId: try GroupKeys(masterKey: edit.dataMessage.groupV2.masterKey).groupId)
                else { return events }
                conversation = stored.conversationId
            } else {
                conversation = try MessageStore.privateConversation(db, serviceId: d.sender)
            }
            // An edit for a blocked group is dropped (upstream `handleEditMessage`).
            if try MessageModifiers.isBlocked(db, conversationId: conversation, sender: d.sender) { return events }
            let ctx = ModifierContext(sender: d.sender, timestamp: edit.dataMessage.timestamp, serverTimestamp: e.serverTimestamp, conversationId: conversation,
                                      source: .someoneElse)
            let pending = PendingModifier(kind: .edit, targetAuthor: d.sender, targetSentAt: edit.targetSentTimestamp, context: ctx,
                                          payload: try edit.serializedBytes(), storedAt: MessageStore.now())
            if let id = try MessageModifiers.apply(db, pending, ourAci: account.aci) {
                events.append(.edit(messageId: id, sender: d.sender, targetTimestamp: edit.targetSentTimestamp, body: edit.dataMessage.body))
            }
        case .decryptionErrorMessage(let bytes):
            let dem = try DecryptionErrorMessage(bytes: bytes)
            try InboundTimestamps.check(dem.timestamp)
            // Only errors about a message this device sent can be answered from our send log.
            if dem.deviceId == account.deviceId {
                let ratchetKey = dem.ratchetKey?.serialize()
                try JobQueue.insert(db, queueType: ConversationJob.queueType,
                                    payload: ConversationJob.resend(requester: d.sender, device: d.senderDevice, timestamp: dem.timestamp,
                                                                    ratchetKey: ratchetKey, wasSenderKey: ratchetKey == nil))
            }
            events.append(.decryptionErrorReported(sender: d.sender, senderDevice: d.senderDevice, timestamp: dem.timestamp, deviceId: dem.deviceId))
        case .storyMessage(let story): events += try handleStoryMessage(story, d, e, db, groupRefreshed: groupRefreshed)
        case .callMessage(let call):
            // Signalling is handled by CallingService (handleCallingMessage); nothing is stored.
            let destination = Self.destination(e) ?? account.aci
            let identity = try ProtocolStore.identityKeyBytes(db, serviceId: d.sender)
            events.append(.callMessage(CallMessageEnvelope(receivedIdentity: identity, sender: d.sender, senderDevice: d.senderDevice,
                                                           destinationIsPni: pniStore.map { destination == $0.ourServiceId } ?? false,
                                                           timestamp: e.clientTimestamp, serverTimestamp: e.serverTimestamp, receivedAt: MessageStore.now(),
                                                           serverGuid: e.serverGuid, message: call)))
        case .nullMessage: events.append(.other(kind: "null", sender: d.sender))
        case .none:
            if !c.hasSenderKeyDistributionMessage && !c.hasPniSignatureMessage { throw ReceiveError.invalidEnvelope("empty Content") }
        }
        return events
    }

    func handleDataMessage(_ m: Signalservice_DataMessage, _ d: Decrypted, _ e: Signalservice_Envelope, _ db: Database,
                           groupRefreshed: Bool = false) throws -> [ReceiveEvent] {
        guard m.timestamp == e.clientTimestamp || !e.hasClientTimestamp else {
            throw ReceiveError.invalidEnvelope("timestamp mismatch \(m.timestamp) != \(e.clientTimestamp)")
        }
        // Dropped (the sender key it carried is kept): unknown flags (processDataMessage), a body
        // past 2 KiB.
        if m.flags & ~InboundLimits.knownFlags != 0 || InboundLimits.bodyTooLong(m.body) { return [] }
        if try MessageStore.find(db, author: d.sender, sentAt: m.timestamp) != nil { return [] }   // duplicate
        // handleDataMessage: a message with an invalid PollCreate is dropped (PollCreateSchema).
        if m.hasPollCreate, MessageModifiers.pollJSON(m.pollCreate) == nil { return [] }
        // A legacy END_SESSION is kept as "Secure session reset", its body and attachments
        // cleared (processDataMessage).
        var m = m
        let isEndSession = m.flags & InboundLimits.endSessionFlag != 0
        if isEndSession {
            m.body = ""
            m.attachments = []
        }
        // A private reply to a group message ("You in …") quotes us, in our 1:1 chat: any other
        // quote naming a group is dropped.
        if m.hasQuote, !Self.mayQuote(m.quote, author: account.aci, inGroup: m.hasGroupV2) { m.clearQuote() }
        let conversation: String
        var groupId: Data? = nil
        var events: [ReceiveEvent] = []
        if m.hasGroupV2, m.groupV2.hasMasterKey {
            guard let g = try groupDestination(db, m.groupV2, sender: d.sender, timestamp: m.timestamp, groupRefreshed: groupRefreshed) else { return [] }
            conversation = g.conversationId
            groupId = g.groupId
            events.append(Self.groupContext(m, sender: d.sender, timestamp: m.timestamp))
            if Self.isGroupUpdateOnly(m) {
                if m.hasProfileKey { try MessageStore.setProfileKey(db, serviceId: d.sender, m.profileKey) }
                return events
            }
        } else {
            conversation = try MessageStore.privateConversation(db, serviceId: d.sender)
        }
        // Blocked contacts and groups (MessageReceiver isBlocked / isGroupBlocked): dropped.
        if try MessageModifiers.isBlocked(db, conversationId: conversation, sender: d.sender) { return [] }
        // A group call started or joined: not a chat message (8.37 handleGroupCallUpdateMessage).
        if m.hasGroupCallUpdate {
            return events + (try handleGroupCallUpdate(m, sender: d.sender, conversationId: conversation, isIncoming: true, db))
        }
        if m.hasProfileKey { try MessageStore.setProfileKey(db, serviceId: d.sender, m.profileKey) }
        let isGroupMessage = m.hasGroupV2 && m.groupV2.hasMasterKey
        // Timer and profile-key updates are not chat messages.
        if m.flags & ConversationState.expirationTimerUpdateFlag != 0 {
            try ConversationState.applyIncomingTimer(db, conversationId: conversation, seconds: m.expireTimer, version: m.expireTimerVersion, from: d.sender,
                                                     sentAt: m.timestamp, isGroup: isGroupMessage, isUpdate: true)
            return events + [.other(kind: "timerUpdate:\(m.timestamp)", sender: d.sender)]
        }
        if m.flags & ConversationState.profileKeyUpdateFlag != 0 { return events + [.other(kind: "profileKeyUpdate:\(m.timestamp)", sender: d.sender)] }
        if (m.hasExpireTimer || m.hasExpireTimerVersion) && (!isEndSession || m.expireTimer > 0) {
            try ConversationState.applyIncomingTimer(db, conversationId: conversation, seconds: m.expireTimer, version: m.expireTimerVersion, from: d.sender,
                                                     sentAt: m.timestamp, isGroup: isGroupMessage, isUpdate: false)
        }
        // A reply or reaction to a story (storyContext).
        var storyId: String? = nil
        switch try storyReplyTarget(m, isGroup: isGroupMessage, conversationId: conversation, sender: d.sender, db) {
        case .drop: return events
        case .story(let id): storyId = id
        case .none: break
        }
        if let storyId, m.hasReaction {
            // A story reaction is a message of its own (`storyReaction`), not a reaction.
            var extra = try Self.storyReplyExtra(db, storyId: storyId)
            extra["storyReaction"] = ["emoji": m.reaction.emoji, "targetAuthorAci": m.storyContext.authorAci,
                                      "targetTimestamp": m.storyContext.sentTimestamp]
            let id = try MessageStore.insert(db, .init(conversationId: conversation, type: "incoming", body: "", sentAt: m.timestamp, source: d.sender,
                                                       sourceDevice: d.senderDevice, serverGuid: e.serverGuid, serverTimestamp: e.serverTimestamp,
                                                       unidentified: d.sealed, extra: extra))
            try db.execute(sql: "UPDATE messages SET storyId = ? WHERE id = ?", arguments: [storyId, id])
            return events + [.storyReply(messageId: id, storyId: storyId, conversationId: conversation, sender: d.sender)]
        }
        let ctx = ModifierContext(sender: d.sender, timestamp: m.timestamp, serverTimestamp: e.serverTimestamp, conversationId: conversation, source: .someoneElse)
        let mods = try MessageModifiers.modifiers(of: m, context: ctx)
        if !mods.isEmpty {
            for mod in mods { try MessageModifiers.apply(db, mod, ourAci: account.aci) }
            // A pin also makes a message of its own (the notification), others none.
            return events + [.other(kind: "modifier:\(m.timestamp)", sender: d.sender)]
        }
        // `requiredProtocolVersion` / `supportedVersionAtReceive`: a message needing a newer
        // app is shown as unsupported.
        let current = Signalservice_DataMessage.ProtocolVersion.current.rawValue
        let isUnsupported = Int(m.requiredProtocolVersion) > current
        // `isMessageEmpty`: nothing to show (a quote or preview alone, say) is not stored; a
        // session reset and an unsupported message are something to show.
        if !isEndSession && !isUnsupported && InboundLimits.isEmpty(m) { return events }
        var extra: [String: Any] = [:]
        if isEndSession { extra["flags"] = Int(InboundLimits.endSessionFlag) }
        if isUnsupported {
            extra["requiredProtocolVersion"] = Int(m.requiredProtocolVersion)
            extra["supportedVersionAtReceive"] = current
        }
        if m.isViewOnce { extra["isViewOnce"] = true }
        if m.hasPollCreate, let poll = MessageModifiers.pollJSON(m.pollCreate) { extra["poll"] = poll }
        if let storyId {
            extra.merge(isGroupMessage ? try Self.storyReplyExtra(db, storyId: storyId) : ["storyId": storyId]) { _, new in new }
        }
        // Mentions and styles (`bodyRanges`), and the quote (`quote`).
        let ranges = Self.bodyRangesJSON(m.bodyRanges)
        if !ranges.isEmpty { extra["bodyRanges"] = ranges }
        let mentionsMe = ranges.contains { $0["mentionAci"] as? String == account.aci }
        if mentionsMe { extra["mentionsMe"] = true }
        if m.hasQuote, let quote = Self.quoteJSON(m.quote) { extra["quote"] = quote }
        if let contact = m.contact.first { extra["contact"] = [SharedContacts.json(contact)] }
        // "Send delivery receipts, but only for … sealed sender messages and not for messages
        // from unaccepted conversations": judged, as upstream, before this message is counted.
        let sendsReceipt = try d.sealed && ConversationState.isAccepted(db, conversationId: conversation, ourAci: account.aci)
        let id = try MessageStore.insert(db, .init(conversationId: conversation, type: "incoming", body: m.body, sentAt: m.timestamp,
                                                   source: d.sender, sourceDevice: d.senderDevice, serverGuid: e.serverGuid,
                                                   serverTimestamp: e.serverTimestamp, unidentified: d.sealed, extra: extra))
        if let storyId { try db.execute(sql: "UPDATE messages SET storyId = ? WHERE id = ?", arguments: [storyId, id]) }
        if mentionsMe { try db.execute(sql: "UPDATE messages SET mentionsMe = 1 WHERE id = ?", arguments: [id]) }
        try MessageStore.storeIncomingBodyAndAttachments(db, messageId: id, conversationId: conversation, sentAt: Int64(m.timestamp),
                                                          attachments: m.attachments)
        if m.hasQuote {
            try MessageStore.storeIncomingAttachments(db, messageId: id, conversationId: conversation, sentAt: Int64(m.timestamp),
                                                      attachments: Self.quoteThumbnails(m.quote), type: .quote)
        }
        if m.hasSticker {
            try MessageStore.storeSticker(db, messageId: id, conversationId: conversation, sentAt: Int64(m.timestamp), messageType: "incoming", m.sticker)
        }
        if let contact = m.contact.first, contact.hasAvatar, contact.avatar.hasAvatar {
            try MessageStore.storeIncomingAttachments(db, messageId: id, conversationId: conversation, sentAt: Int64(m.timestamp),
                                                      attachments: [contact.avatar.avatar], type: .contact)
        }
        try MessageStore.storePreviews(db, messageId: id, conversationId: conversation, sentAt: Int64(m.timestamp), messageType: "incoming",
                                       body: m.body, m.preview)
        // The message's own timer starts when it is read.
        try ConversationState.setMessageTimer(db, messageId: id, seconds: m.expireTimer, startedAt: nil)
        try MessageModifiers.applyPending(db, author: d.sender, sentAt: m.timestamp, ourAci: account.aci)
        // Delivery receipt, committed with the message.
        if sendsReceipt {
            try JobQueue.insert(db, queueType: ConversationJob.queueType, payload: ConversationJob.receipts(
                .delivery, [ReceiptTarget(messageId: id, conversationId: conversation, senderAci: d.sender, timestamp: m.timestamp)]))
        }
        let replyEvent: [ReceiveEvent] = storyId.map { [.storyReply(messageId: id, storyId: $0, conversationId: conversation, sender: d.sender)] } ?? []
        return events + replyEvent + [.message(messageId: id, conversationId: conversation, sender: d.sender, senderDevice: d.senderDevice, timestamp: m.timestamp,
                                  body: m.body, sealed: d.sealed, groupId: groupId ?? d.groupId)]
    }

    func handleSyncMessage(_ s: Signalservice_SyncMessage, _ d: Decrypted, _ db: Database) throws -> [ReceiveEvent] {
        var events: [ReceiveEvent] = []
        if case .viewOnceOpen(let v)? = s.content, let author = MessageModifiers.aci(v.senderAciBinary, v.senderAci) {
            let ctx = ModifierContext(sender: account.aci, timestamp: v.timestamp, serverTimestamp: 0, conversationId: "", source: .sync)
            try MessageModifiers.apply(db, PendingModifier(kind: .viewOnceOpen, targetAuthor: author, targetSentAt: v.timestamp, context: ctx,
                                                           payload: Data(), storedAt: MessageStore.now()), ourAci: account.aci)
            events.append(.sync(kind: "viewOnceOpen", senderDevice: d.senderDevice))
        }
        if case .messageRequestResponse(let r)? = s.content, let type = MessageRequestResponse(rawValue: r.type.rawValue) {
            var conversation: String? = nil
            if r.hasGroupID {
                conversation = try String.fetchOne(db, sql: "SELECT id FROM conversations WHERE groupId = ?", arguments: [r.groupID.base64EncodedString()])
            } else if let aci = MessageModifiers.aci(r.threadAciBinary, r.threadAci) {
                conversation = try MessageStore.privateConversation(db, serviceId: aci)
            }
            if let conversation {
                try ConversationState.applyResponse(db, conversationId: conversation, type, ourAci: account.aci)
            }
            events.append(.sync(kind: "messageRequestResponse", senderDevice: d.senderDevice))
        }
        if case .verified? = s.content {
            // Upstream: "Got verified sync message, dropping". Verification travels between our
            // devices in the storage service (ContactRecord.identityState), which is merged
            // with the key-match rules of `updateIdentityAfterSync`; a sync message could
            // otherwise replace a contact's identity key outright.
            events.append(.sync(kind: "verified", senderDevice: d.senderDevice))
        }
        if case .deleteForMe(let dfm)? = s.content {
            try DeleteForMe.apply(db, dfm, ourAci: account.aci)
            events.append(.sync(kind: "deleteForMe", senderDevice: d.senderDevice))
        }
        // StickerPackOperation (install / remove on another of our devices).
        for op in s.stickerPackOperation {
            guard let job = StickerPackOperationJob(op) else { continue }
            try JobQueue.insert(db, queueType: StickerPackOperationJob.queueType, payload: job)
            events.append(.sync(kind: "stickerPackOperation", senderDevice: d.senderDevice))
        }
        for r in s.read {
            guard let sender = Self.serviceIdString(binary: r.hasSenderAciBinary ? r.senderAciBinary : nil, string: r.hasSenderAci ? r.senderAci : nil) else { continue }
            _ = try MessageStore.applyReadSync(db, sender: sender, timestamp: r.timestamp, viewed: false)
        }
        for v in s.viewed {
            guard let sender = Self.serviceIdString(binary: v.hasSenderAciBinary ? v.senderAciBinary : nil, string: v.hasSenderAci ? v.senderAci : nil) else { continue }
            _ = try MessageStore.applyReadSync(db, sender: sender, timestamp: v.timestamp, viewed: true)
        }
        if !s.read.isEmpty { events.append(.sync(kind: "read", senderDevice: d.senderDevice)) }
        if !s.viewed.isEmpty { events.append(.sync(kind: "viewed", senderDevice: d.senderDevice)) }

        switch s.content {
        case .contacts(let c):
            if c.hasBlob {
                try JobQueue.insert(db, queueType: ContactSync.queueType,
                                    payload: ContactSync.Job(pointer: try c.blob.serializedBytes() as Data, complete: c.complete))
            }
            return events + [.sync(kind: "contacts", senderDevice: d.senderDevice)]
        case .configuration(let c):
            if c.hasReadReceipts { try Items.set(db, "read-receipt-setting", c.readReceipts) }
            if c.hasTypingIndicators { try Items.set(db, "typingIndicators", c.typingIndicators) }
            if c.hasLinkPreviews { try Items.set(db, "linkPreviews", c.linkPreviews) }
            if c.hasUnidentifiedDeliveryIndicators { try Items.set(db, "sealedSenderIndicators", c.unidentifiedDeliveryIndicators) }
            return events + [.sync(kind: "configuration", senderDevice: d.senderDevice)]
        case .keys(let k):
            if k.hasAccountEntropyPool, AccountEntropyPool.isValid(k.accountEntropyPool) {
                try Items.set(db, "accountEntropyPool", k.accountEntropyPool)
                try Items.set(db, "masterKey", try AccountEntropyPool.deriveSvrKey(k.accountEntropyPool).base64EncodedString())
            } else if k.hasMaster, k.master.count == 32 {
                try Items.set(db, "masterKey", k.master.base64EncodedString())
            }
            if k.hasMediaRootBackupKey { try Items.set(db, "backupMediaRootKey", k.mediaRootBackupKey.base64EncodedString()) }
            // `syncAfterNewKey`: storage written under the new key is fetched again.
            if k.hasAccountEntropyPool || k.hasMaster { try JobQueue.insert(db, queueType: StorageService.queueType, payload: StorageService.Job()) }
            return events + [.sync(kind: "keys", senderDevice: d.senderDevice)]
        case .fetchLatest(let f):
            if f.type == .storageManifest { try JobQueue.insert(db, queueType: StorageService.queueType, payload: StorageService.Job()) }
            return events + [.sync(kind: "fetchLatest", senderDevice: d.senderDevice)]
        case .callEvent(let ce):
            // `onCallEventSync`: a call on another of our devices (updateCallHistoryFromRemoteEvent).
            if let details = try? CallHistoryProto.details(ce, eventSource: "onCallEventSync", eventTimestamp: MessageStore.now()) {
                try CallHistoryStore.apply(db, details)
            }
            return events + [.callHistoryChanged, .sync(kind: "callEvent", senderDevice: d.senderDevice)]
        case .callLogEvent(let le):
            try CallHistoryStore.applyLogEvent(db, le, now: MessageStore.now())
            return events + [.callHistoryChanged, .sync(kind: "callLogEvent", senderDevice: d.senderDevice)]
        case .callLinkUpdate(let u):
            // `onCallLinkUpdateSync`
            // (Type DELETE was superseded by the storage service.)
            guard u.hasRootKey, u.rootKey.count >= 16 else { return events + [.sync(kind: "callLinkUpdate", senderDevice: d.senderDevice)] }
            try CallLinkStore.applyUpdateSync(db, rootKey: u.rootKey, adminKey: u.hasAdminPasskey && !u.adminPasskey.isEmpty ? u.adminPasskey : nil,
                                              now: MessageStore.now())
            return events + [.callHistoryChanged, .sync(kind: "callLinkUpdate", senderDevice: d.senderDevice)]
        case .blocked(let b):
            // `handleBlocked`: the newly blocked get a BLOCK response, the newly unblocked an
            // ACCEPT (with their notices), before the lists are replaced.
            let snapshot = try BlockedList.snapshot(db, b)
            let acis = Set(snapshot.acis.map(\.id)), numbers = Set(snapshot.numbers.map(\.id))
            let groups = Set(snapshot.groups.map(\.id))
            let groupsWereBlocked = Set(try BlockedList.groups.entries(db).map(\.id))
            // A contact is blocked by id or by number (BlockedList.contains): compared as a whole.
            for id in try acis.union(BlockedList.serviceIds.entries(db).map(\.id)).union(String.fetchAll(db, sql: """
                SELECT serviceId FROM conversations WHERE type = 'private' AND serviceId IS NOT NULL AND e164 IN (SELECT value FROM json_each(?))
                """, arguments: [try MessageStore.jsonString(Array(numbers.union(BlockedList.numbers.entries(db).map(\.id))))])).sorted() {
                guard let row = try Row.fetchOne(db, sql: "SELECT id, e164 FROM conversations WHERE type = 'private' AND serviceId = ?", arguments: [id])
                else { continue }
                let block = acis.contains(id) || (row["e164"] as String?).map(numbers.contains) == true
                guard try block != BlockedList.contains(db, contact: id) else { continue }
                try ConversationState.applyResponse(db, conversationId: row["id"], block ? .block : .accept, ourAci: account.aci)
            }
            for (id, block) in groups.subtracting(groupsWereBlocked).map({ ($0, true) }) + groupsWereBlocked.subtracting(groups).map({ ($0, false) }) {
                guard let c = try String.fetchOne(db, sql: "SELECT id FROM conversations WHERE groupId = ?", arguments: [id]) else { continue }
                try ConversationState.applyResponse(db, conversationId: c, block ? .block : .accept, ourAci: account.aci)
            }
            try BlockedList.numbers.save(db, snapshot.numbers)
            try BlockedList.serviceIds.save(db, snapshot.acis)
            try BlockedList.groups.save(db, snapshot.groups)
            return events + [.sync(kind: "blocked", senderDevice: d.senderDevice)]
        case .sent(let sent):
            let destination = Self.serviceIdString(binary: sent.hasDestinationServiceIDBinary ? sent.destinationServiceIDBinary : nil,
                                                   string: sent.hasDestinationServiceID ? sent.destinationServiceID : nil)
            if sent.hasEditMessage, sent.editMessage.hasDataMessage {
                let em = sent.editMessage.dataMessage
                if InboundLimits.bodyTooLong(em.body) { return [.sync(kind: "sentEdit", senderDevice: d.senderDevice)] }
                let conv = em.hasGroupV2 && em.groupV2.hasMasterKey ? try MessageStore.groupConversation(db, masterKey: em.groupV2.masterKey).id
                    : try destination.map { try MessageStore.privateConversation(db, serviceId: $0) } ?? ""
                let ctx = ModifierContext(sender: account.aci, timestamp: em.timestamp, serverTimestamp: 0, conversationId: conv,
                                          source: .sync, linked: try LinkedRecipients(db, sent: sent, ourAci: account.aci))
                try MessageModifiers.apply(db, PendingModifier(kind: .edit, targetAuthor: account.aci, targetSentAt: sent.editMessage.targetSentTimestamp,
                                                               context: ctx, payload: try sent.editMessage.serializedBytes(), storedAt: MessageStore.now()),
                                           ourAci: account.aci)
                return [.sync(kind: "sentEdit", senderDevice: d.senderDevice)]
            }
            if sent.hasStoryMessage || (!sent.hasMessage && !sent.storyMessageRecipients.isEmpty) {
                // Stories off: our other devices' stories and recipient updates are dropped too.
                if try InboundLimits.storiesDisabled(db) { return [.sync(kind: "sentStory", senderDevice: d.senderDevice)] }
                return try handleSentStory(sent, d, db)
            }
            guard sent.hasMessage else { return [.sync(kind: "sent", senderDevice: d.senderDevice)] }
            let existing = try MessageStore.find(db, author: account.aci, sentAt: sent.timestamp)
            guard DeliveryRules.transcript(update: sent.isRecipientUpdate, exists: existing != nil) else { return [] }
            if let existing {
                try LinkedRecipients.merge(db, id: existing, sent: sent)
                return [.sync(kind: "sentRecipientUpdate", senderDevice: d.senderDevice)]
            }
            var m = sent.message
            if m.hasQuote, !Self.mayQuote(m.quote, author: destination, inGroup: m.hasGroupV2) { m.clearQuote() }
            let conversation: String
            if m.hasGroupV2, m.groupV2.hasMasterKey {
                conversation = try MessageStore.groupConversation(db, masterKey: m.groupV2.masterKey).id
            } else if let destination {
                conversation = try MessageStore.privateConversation(db, serviceId: destination)
            } else {
                throw ReceiveError.invalidEnvelope("sent transcript without destination")
            }
            // Our other device changed the group: no message of ours either.
            if Self.isGroupUpdateOnly(m) {
                return [Self.groupContext(m, sender: account.aci, timestamp: sent.timestamp), .sync(kind: "sentGroupUpdate", senderDevice: d.senderDevice)]
            }
            // Our other device joined a group call: no message, and never a new call.
            if m.hasGroupCallUpdate {
                return try handleGroupCallUpdate(m, sender: account.aci, conversationId: conversation, isIncoming: false, db)
                    + [.sync(kind: "sentGroupCallUpdate", senderDevice: d.senderDevice)]
            }
            if m.hasPollCreate, MessageModifiers.pollJSON(m.pollCreate) == nil { return [] }
            if m.flags & ConversationState.expirationTimerUpdateFlag != 0 {
                try ConversationState.applyIncomingTimer(db, conversationId: conversation, seconds: m.expireTimer, version: m.expireTimerVersion,
                                                         from: account.aci, sentAt: sent.timestamp, isGroup: m.hasGroupV2, isUpdate: true)
                return [.sync(kind: "sentTimer", senderDevice: d.senderDevice)]
            }
            let syncCtx = ModifierContext(sender: account.aci, timestamp: sent.timestamp, serverTimestamp: 0, conversationId: conversation, source: .sync)
            let syncMods = try MessageModifiers.modifiers(of: m, context: syncCtx)
            if !syncMods.isEmpty {
                for mod in syncMods { try MessageModifiers.apply(db, mod, ourAci: account.aci) }
                return [.sync(kind: "sentModifier", senderDevice: d.senderDevice)]
            }
            let now = MessageStore.now()
            let start = LinkedRecipients.start(sent, now: now)
            guard !LinkedRecipients.expired(start: start, seconds: m.expireTimer, now: now) else { return [] }
            let recipients = try LinkedRecipients(db, sent: sent, ourAci: account.aci)
            let ranges = Self.bodyRangesJSON(m.bodyRanges)
            let sentRanges: [String: Any] = ranges.isEmpty ? [:] : ["bodyRanges": ranges]
            let id = try MessageStore.insert(db, .init(conversationId: conversation, type: "outgoing", body: m.body, sentAt: sent.timestamp,
                                                       source: account.aci, sourceDevice: d.senderDevice, serverGuid: nil, serverTimestamp: nil,
                                                       unidentified: false,
                                                       extra: ["sendStateByConversationId": recipients.states,
                                                               "unidentifiedDeliveries": recipients.sealed,
                                                               "expirationStartTimestamp": start]
                                                           .merging(m.isViewOnce ? ["isViewOnce": true, "isErased": true] : [:]) { a, _ in a }
                                                           .merging(sentRanges) { a, _ in a }
                                                           .merging(m.hasPollCreate ? ["poll": MessageModifiers.pollJSON(m.pollCreate) as Any] : [:]) { a, _ in a }
                                                           .merging(m.hasQuote ? Self.quoteJSON(m.quote).map { ["quote": $0] } ?? [:] : [:]) { a, _ in a }
                                                           .merging(m.contact.first.map { ["contact": [SharedContacts.json($0)]] } ?? [:]) { a, _ in a }))
            if m.isViewOnce {
                try MessageModifiers.erase(db, id)
            } else {
                try storeTranscriptMedia(db, id: id, conversation: conversation, timestamp: sent.timestamp, message: m)
            }
            try ConversationState.setMessageTimer(db, messageId: id, seconds: m.expireTimer, startedAt: start)
            try MessageModifiers.applyPending(db, author: account.aci, sentAt: sent.timestamp, ourAci: account.aci)
            guard let body = try LinkedRecipients.visibleBody(db, id: id, now: MessageStore.now()) else {
                return [.sync(kind: "sent", senderDevice: d.senderDevice)]
            }
            return [.sentTranscript(messageId: id, conversationId: conversation, destination: destination ?? "", timestamp: sent.timestamp, body: body)]
        case .some(let other):
            return events + [.sync(kind: String(describing: other).components(separatedBy: "(").first ?? "unknown", senderDevice: d.senderDevice)]
        case .none:
            return events.isEmpty ? [.sync(kind: "empty", senderDevice: d.senderDevice)] : events
        }
    }

    private func storeTranscriptMedia(_ db: Database, id: String, conversation: String, timestamp: UInt64,
                                      message m: Signalservice_DataMessage) throws {
        if m.hasSticker {
            try MessageStore.storeSticker(db, messageId: id, conversationId: conversation, sentAt: Int64(timestamp), messageType: "outgoing", m.sticker)
        }
        try MessageStore.storePreviews(db, messageId: id, conversationId: conversation, sentAt: Int64(timestamp), messageType: "outgoing",
                                       body: m.body, m.preview)
        try MessageStore.storeIncomingBodyAndAttachments(db, messageId: id, conversationId: conversation, sentAt: Int64(timestamp),
                                                      attachments: m.attachments)
        if let contact = m.contact.first, contact.hasAvatar, contact.avatar.hasAvatar {
            try MessageStore.storeIncomingAttachments(db, messageId: id, conversationId: conversation, sentAt: Int64(timestamp),
                                                      attachments: [contact.avatar.avatar], type: .contact)
        }
        if m.hasQuote {
            try MessageStore.storeIncomingAttachments(db, messageId: id, conversationId: conversation, sentAt: Int64(timestamp),
                                                      attachments: Self.quoteThumbnails(m.quote), type: .quote)
        }
    }
}

extension MessageReceiver {
    /// `processGroupV2Context` ("groupV2 context without masterKey"): whatever names a group
    /// names it by its key. Judged as a group message in one place and as a 1:1 message in
    /// another, one without it would pass the story checks of neither.
    static func checkGroupContexts(_ c: Signalservice_Content) throws {
        func check(_ m: Signalservice_DataMessage) throws { if m.hasGroupV2 { try check(m.groupV2) } }
        func check(_ s: Signalservice_StoryMessage) throws { if s.hasGroup { try check(s.group) } }
        func check(_ g: Signalservice_GroupContextV2) throws {
            guard g.masterKey.count == 32 else { throw ReceiveError.invalidEnvelope("group context without a group master key") }
        }
        switch c.content {
        case .dataMessage(let m): try check(m)
        case .editMessage(let e): try check(e.dataMessage)
        case .storyMessage(let s): try check(s)
        case .syncMessage(let s):
            guard case .sent = s.content else { return }
            if s.sent.hasMessage { try check(s.sent.message) }
            if s.sent.hasEditMessage { try check(s.sent.editMessage.dataMessage) }
            if s.sent.hasStoryMessage { try check(s.sent.storyMessage) }
        default: break
        }
    }

    /// A group update (a change and nothing else) is not a chat message (`isGroupUpdate`).
    static func isGroupUpdateOnly(_ m: Signalservice_DataMessage) -> Bool {
        m.hasGroupV2 && m.groupV2.hasMasterKey && m.groupV2.hasGroupChange && m.body.isEmpty && m.attachments.isEmpty && !m.hasQuote && !m.hasSticker
            && m.contact.isEmpty
    }

    static func groupContext(_ m: Signalservice_DataMessage, sender: String, timestamp: UInt64) -> ReceiveEvent {
        .groupContext(masterKey: m.groupV2.masterKey, revision: Int(m.groupV2.revision), groupChange: m.groupV2.hasGroupChange ? m.groupV2.groupChange : nil,
                      deleteData: GroupDeleteData(m.groupV2, sender: sender), sender: sender, timestamp: timestamp)
    }

    /// `processBodyRange`: mentions (by ACI) and styles, as upstream keeps them.
    /// `MAX_PER_TYPE` (ts/util/BodyRange.node.ts): mentions, and ranges of each style, past
    /// these are dropped.
    static let maxBodyRangesPerType = 250

    /// `filterAndClean`: mentions and styled ranges, at most 250 of each kind; a range with no
    /// valid ACI mention or with style NONE is dropped.
    static func bodyRangesJSON(_ ranges: [Signalservice_BodyRange]) -> [[String: Any]] {
        var counts: [String: Int] = [:]
        func admit(_ kind: String) -> Bool {
            counts[kind, default: 0] += 1
            return counts[kind]! <= maxBodyRangesPerType
        }
        return ranges.compactMap { r in
            var out: [String: Any] = ["start": r.start, "length": r.length]
            switch r.associatedValue {
            case .mentionAci?, .mentionAciBinary?:
                guard let aci = serviceIdString(binary: r.mentionAciBinary.isEmpty ? nil : r.mentionAciBinary,
                                                string: r.mentionAci.isEmpty ? nil : r.mentionAci),
                      // 8.39: a mention of anything but an ACI is dropped.
                      (try? Aci.parseFrom(serviceIdString: aci)) != nil, admit("mention") else { return nil }
                out["mentionAci"] = aci
            case .style(let style)?:
                guard style.rawValue != 0, admit("style:\(style.rawValue)") else { return nil }
                out["style"] = style.rawValue
            case nil: return nil
            }
            return out
        }
    }

    /// A quote's thumbnails (the first quoted attachment's, upstream shows one), to download.
    static func quoteThumbnails(_ q: Signalservice_DataMessage.Quote) -> [Signalservice_AttachmentPointer] {
        q.attachments.prefix(1).compactMap { $0.hasThumbnail ? $0.thumbnail : nil }
    }

    /// handleDataMessage's "Dropping quote with groupId outside of 1:1" / "from wrong author":
    /// `author` is whose group messages a private reply in this direction can quote.
    static func mayQuote(_ q: Signalservice_DataMessage.Quote, author: String?, inGroup: Bool) -> Bool {
        guard q.hasGroupID, !q.groupID.isEmpty else { return true }
        return !inGroup && author != nil
            && serviceIdString(binary: q.hasAuthorAciBinary ? q.authorAciBinary : nil, string: q.hasAuthorAci ? q.authorAci : nil) == author
    }

    /// The quote's reference (`quote`: id = the quoted message's timestamp, its author and text).
    static func quoteJSON(_ q: Signalservice_DataMessage.Quote) -> [String: Any]? {
        guard let author = serviceIdString(binary: q.hasAuthorAciBinary ? q.authorAciBinary : nil, string: q.hasAuthorAci ? q.authorAci : nil) else { return nil }
        // processQuote keeps the first quoted attachment.
        let attachments: [[String: Any]] = q.attachments.prefix(1).map { a in
            var o: [String: Any] = ["contentType": MessageAttachment.contentTypeOrOctetStream(a.contentType)]
            if a.hasFileName { o["fileName"] = MessageAttachment.safeFileName(a.fileName) }
            return o
        }
        var out: [String: Any] = ["id": q.id, "authorAci": author, "attachments": attachments, "isGiftBadge": q.type == .giftBadge]
        if q.hasGroupID {
            if q.groupID.count == 32 { out["groupId"] = q.groupID.base64EncodedString() }
            else { out["isPrivateReplyGroupUnknown"] = true }
        }
        if q.hasText { out["text"] = q.text }
        let ranges = bodyRangesJSON(q.bodyRanges)
        if !ranges.isEmpty { out["bodyRanges"] = ranges }
        return out
    }
}
