// Incoming messages and permission changes: production MessageReceiver against the Lean model in
// Verification/Receive. `decisions` judges random messages on random permissions (`dispatch`, on
// a real database). `runs` follows whole lifecycles through the receive pipeline itself
// (`handleIncoming`, `processCachedNow`, `refreshGroup`) with envelopes encrypted by libsignal:
// permissions change while envelopes are cached, waiting for their group, deferred after a
// failed refresh, and across restarts.
//
// Run through Tools/verify-receive.sh, or set SEREIN_RECEIVE_ORACLE to the oracle executable.

import Foundation
import GRDB
import LibSignalClient
import MessageParsing
import SignalProtos
import Synchronization
import Testing
@testable import SignalCore

enum ReceiveOracle {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../../../Verification/Receive").standardized
    static var path: String {
        ProcessInfo.processInfo.environment["SEREIN_RECEIVE_ORACLE"] ?? root.appendingPathComponent(".lake/build/bin/oracle").path
    }
    static var available: Bool { FileManager.default.isExecutableFile(atPath: path) }

    static func call(_ mode: String, _ lines: [String]) throws -> [String] {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("serein-receive-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let inURL = dir.appendingPathComponent("in.txt"), outURL = dir.appendingPathComponent("out.txt")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: inURL)
        FileManager.default.createFile(atPath: outURL.path, contents: nil)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = [mode]
        p.standardInput = try FileHandle(forReadingFrom: inURL)
        p.standardOutput = try FileHandle(forWritingTo: outURL)
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw IdentityOracle.Failed() }
        return String(decoding: try Data(contentsOf: outURL), as: UTF8.self).split(separator: "\n").map(String.init)
    }
}

/// The model's message kinds, in its order.
private enum Kind: Int, CaseIterable { case message, update, edit, story, typing, receipt, call, retry, sync, none }

private struct Msg {
    var src = 1
    var encrypted = true, sealed = true, storyFlag = false
    var kind = Kind.message
    var group: Int?
    var rev = 0
    var reply = false, delete = false, keyless = false

    var code: String {
        let b = { (x: Bool) in x ? "1" : "0" }
        return [String(src), b(encrypted), b(sealed), b(storyFlag), String(kind.rawValue), group.map(String.init) ?? "-", String(rev), b(reply), b(delete),
                b(keyless)].joined(separator: " ")
    }

    static func random(_ r: inout SplitMix) -> Msg {
        var m = Msg()
        m.src = r.coin(8) ? 0 : 1 + r.below(3)
        // Mostly what has the most checks.
        m.kind = r.coin() ? [.message, .message, .update, .story, .edit][r.below(5)] : Kind.allCases[r.below(Kind.allCases.count)]
        if m.src == 0, r.coin() { m.kind = .sync }
        m.encrypted = !r.coin(10)
        m.sealed = r.coin()
        m.storyFlag = r.coin(6)
        m.reply = r.coin(4)
        m.delete = r.coin(5)
        if !r.coin(3) { m.group = r.coin(4) ? 11 : 10 }
        m.rev = r.below(4)
        m.keyless = m.group == nil && r.coin(10)
        return m
    }
}

private struct Grp: Equatable {
    var rev = 0
    var members: [Int] = [], admins: [Int] = []
    var announce = false, terminated = false

    static func code(_ g: Grp?) -> String {
        guard let g else { return "-" }
        return "\(g.rev)/\(list(g.members))/\(list(g.admins))/\(g.announce ? 1 : 0)/\(g.terminated ? 1 : 0)"
    }

    static func random(_ r: inout SplitMix) -> Grp? {
        if r.coin(6) { return nil }
        let members = (0..<4).filter { _ in !r.coin(5) }
        return Grp(rev: r.below(4), members: members, admins: members.filter { _ in r.coin() }, announce: r.coin(3), terminated: r.coin(8))
    }
}

private struct Perms {
    var blocked: [Int] = [], blockedNumbers: [Int] = [], blockedGroups: [Int] = []
    var storiesOff = false
    var shares: [Int] = [], accepted: [Int] = []
    var groups: [Int: Grp] = [:]

    var code: String {
        [list(blocked), list(blockedNumbers), list(blockedGroups), storiesOff ? "1" : "0", list(shares), list(accepted), Grp.code(groups[10]),
         Grp.code(groups[11])].joined(separator: " ")
    }

    static func random(_ r: inout SplitMix) -> Perms {
        let pick = { (r: inout SplitMix, xs: [Int], p: Int) in xs.filter { _ in r.coin(p) } }
        var p = Perms()
        p.blocked = pick(&r, [1, 2, 3], 6)
        p.blockedNumbers = pick(&r, [1, 2, 3], 9)
        p.blockedGroups = pick(&r, [10, 11], 6)
        p.storiesOff = r.coin(6)
        p.shares = pick(&r, [0, 1, 2, 3], 2)
        p.accepted = pick(&r, [1, 2, 3, 10, 11], 2)
        p.groups[10] = Grp.random(&r)
        p.groups[11] = Grp.random(&r)
        return p
    }

    /// One thing changes, as it does in the app.
    mutating func change(_ r: inout SplitMix) {
        let q = Perms.random(&r)
        switch r.below(8) {
        case 0: blocked = q.blocked
        case 1: blockedNumbers = q.blockedNumbers
        case 2: blockedGroups = q.blockedGroups
        case 3: storiesOff = q.storiesOff
        case 4: shares = q.shares
        case 5: accepted = q.accepted
        default: groups[r.coin(3) ? 11 : 10] = r.coin() ? q.groups[10] : q.groups[11]
        }
    }
}

/// An account with three contacts and two groups, and its other device. Everyone can encrypt to it.
private final class World {
    let db: SignalDatabase
    let databaseURL: URL
    let account: Account
    let acis: [String]
    let numbers = (0..<4).map { "+1415555010\($0)" }
    let groupKeys: [Int: GroupKeys]
    let trust = IdentityKeyPair.generate(), server = IdentityKeyPair.generate()
    let stores: [InMemorySignalProtocolStore]
    let certificates: [SenderCertificate]
    let ours: ProtocolAddress
    /// Conversation id → the model's number for the chat.
    var chats: [String: Int] = [:]
    /// Every envelope has its own timestamp.
    let base = UInt64(Date().timeIntervalSince1970 * 1000) - 3_600_000

    init(reopenKey: Data? = nil) throws {
        if let reopenKey {
            databaseURL = FileManager.default.temporaryDirectory.appendingPathComponent("lifecycle-\(UUID()).sqlite")
            db = try SignalDatabase(url: databaseURL, key: reopenKey)
        } else {
            (db, databaseURL) = try LinkedClient.temporaryDatabase()
        }
        let us = UUID().uuidString.lowercased()
        let acis = [us] + (1..<4).map { _ in UUID().uuidString.lowercased() }
        self.acis = acis
        let identity = IdentityKeyPair.generate()
        let account = Account(aci: us, pni: nil, number: numbers[0], deviceId: 2, password: "pw", deviceName: "rig", aciIdentity: identity, pniIdentity: nil,
                              aciRegistrationId: 1, pniRegistrationId: nil, profileKey: nil, masterKey: nil, accountEntropyPool: nil, readReceipts: false)
        self.account = account
        groupKeys = [10: try GroupKeys(masterKey: Data(repeating: 10, count: 32)), 11: try GroupKeys(masterKey: Data(repeating: 11, count: 32))]
        let ours = try ProtocolAddress(name: us, deviceId: 2)
        self.ours = ours
        // Our other device has our identity; the contacts have their own.
        let stores = (0..<4).map { InMemorySignalProtocolStore(identity: $0 == 0 ? identity : .generate(), registrationId: UInt32(10 + $0)) }
        self.stores = stores
        let signer = try ServerCertificate(keyId: 1, publicKey: server.publicKey, trustRoot: trust.privateKey)
        let server = self.server, numbers = self.numbers, base = self.base
        certificates = try (0..<4).map { i in
            try SenderCertificate(sender: try SealedSenderAddress(e164: numbers[i], uuidString: acis[i], deviceId: 1),
                                  publicKey: try stores[i].identityKeyPair(context: NullContext()).publicKey, expiration: base + 100_000_000,
                                  signerCertificate: signer, signerKey: server.privateKey)
        }
        let bundle = KeyBundle.generate(identity: identity, oneTimeCount: 4)
        try db.pool.write { db in
            try account.save(db)
            try bundle.store(into: account.aciStore(), db)
        }
        for i in 0..<4 {
            let keys = try PreKeyBundle(registrationId: 1, deviceId: 2, prekeyId: bundle.oneTime[i].id, prekey: try bundle.oneTime[i].publicKey(),
                                        signedPrekeyId: bundle.signed.id, signedPrekey: try bundle.signed.publicKey(),
                                        signedPrekeySignature: bundle.signed.signature, identity: identity.identityKey,
                                        kyberPrekeyId: bundle.oneTimeKyber[i].id, kyberPrekey: try bundle.oneTimeKyber[i].publicKey(),
                                        kyberPrekeySignature: bundle.oneTimeKyber[i].signature)
            try processPreKeyBundle(keys, for: ours, ourAddress: try ProtocolAddress(name: acis[i], deviceId: 1), sessionStore: stores[i],
                                    identityStore: stores[i], context: NullContext())
        }
    }

    func close() {
        try? db.pool.close()
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: databaseURL.path + suffix) }
    }

    /// Synchronous: the rig is one thread, and blocks briefly.
    func write<T>(_ body: (Database) throws -> T) throws -> T { try db.pool.write(body) }
    func read<T>(_ body: (Database) throws -> T) throws -> T { try db.pool.read(body) }

    // MARK: permissions

    /// Nothing but the account, its keys and its sessions.
    func clear(_ db: Database) throws {
        for t in ["messages", "conversations", "unprocessed", "jobs"] { try db.execute(sql: "DELETE FROM \(t)") }
        try db.execute(sql: "DELETE FROM items WHERE id = ?", arguments: [MessageModifiers.pendingKey])
        chats = [:]
    }

    func apply(_ p: Perms, _ db: Database) throws {
        for a in 0..<4 {
            let id = try MessageStore.privateConversation(db, serviceId: acis[a])
            try db.execute(sql: "UPDATE conversations SET e164 = ? WHERE id = ?", arguments: [numbers[a], id])
            try MessageStore.updateConversationJSON(db, conversationId: id) { json in
                json["profileSharing"] = p.shares.contains(a)
                json["messageRequestResponseType"] = p.accepted.contains(a) ? MessageRequestResponse.accept.rawValue : nil
            }
            try seed(db, id, a, authors: [a])
        }
        for (g, keys) in groupKeys.sorted(by: { $0.key < $1.key }) {
            guard let st = p.groups[g] else {
                if let old = try GroupStore.find(db, groupId: keys.groupId)?.conversationId {
                    try db.execute(sql: "DELETE FROM messages WHERE conversationId = ?", arguments: [old])
                    try db.execute(sql: "DELETE FROM conversations WHERE id = ?", arguments: [old])
                }
                continue
            }
            let id = try GroupStore.conversation(db, keys: keys).conversationId
            var state = GroupV2State()
            state.revision = st.rev
            state.membersV2 = st.members.map { GroupMember(aci: acis[$0], role: st.admins.contains($0) ? 2 : 1, joinedAtVersion: 0) }
            state.announcementsOnly = st.announce
            state.terminated = st.terminated
            // The receive oracle replaces the entire simulated permission snapshot.
            // Its next world can be older than the last, unlike a production refresh.
            if let previous = try GroupStore.load(db, conversationId: id)?.state, previous.revision > state.revision {
                try MessageStore.updateConversationJSON(db, conversationId: id) { $0["revision"] = nil }
            }
            try GroupStore.save(db, conversationId: id, state: state, ourAci: account.aci)
            try MessageStore.updateConversationJSON(db, conversationId: id) { json in
                json["messageRequestResponseType"] = p.accepted.contains(g) ? MessageRequestResponse.accept.rawValue : nil
            }
            try seed(db, id, g, authors: [0, 1, 2, 3])
        }
        try BlockedList.serviceIds.save(db, p.blocked.map { (acis[$0], nil) })
        try BlockedList.numbers.save(db, p.blockedNumbers.map { (numbers[$0], nil) })
        try BlockedList.groups.save(db, p.blockedGroups.map { (groupKeys[$0]!.groupId.base64EncodedString(), nil) })
        try Items.set(db, "hasStoriesDisabled", p.storiesOff)
    }

    /// Every chat has a message (so that an unaccepted one is a message request) and a story by
    /// everyone who may reply to their own.
    private func seed(_ db: Database, _ id: String, _ chat: Int, authors: [Int]) throws {
        chats[id] = chat
        if try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM messages WHERE conversationId = ?)", arguments: [id]) == true { return }
        _ = try MessageStore.insert(db, .init(conversationId: id, type: "incoming", body: "before", sentAt: base - 900_000 - UInt64(chat), source: acis[3],
                                              sourceDevice: 1, serverGuid: nil, serverTimestamp: nil, unidentified: true))
        for a in authors {
            var story = Signalservice_StoryMessage()
            story.textAttachment = LinkedClient.text("story")
            _ = try StoryStore.insert(db, .init(conversationId: id, source: acis[a], sourceDevice: 1, sentAt: storyTime(chat, a), serverTimestamp: nil,
                                                serverGuid: nil, story: story, outgoing: false))
        }
    }

    func storyTime(_ chat: Int, _ author: Int) -> UInt64 { base - 100_000 + UInt64(chat * 10 + author) }

    // MARK: messages

    func timestamp(_ n: Int) -> UInt64 { base + UInt64(n) }

    func content(_ m: Msg, _ n: Int, _ r: inout SplitMix) throws -> Signalservice_Content {
        let t = timestamp(n)
        var context = Signalservice_GroupContextV2()
        context.revision = UInt32(m.rev)
        if let g = m.group { context.masterKey = groupKeys[g]!.masterKey } else if r.coin() { context.masterKey = Data(repeating: 1, count: r.coin() ? 0 : 5) }
        var c = Signalservice_Content()
        func data(_ body: String) -> Signalservice_DataMessage {
            var d = Signalservice_DataMessage()
            d.timestamp = t
            d.body = body
            if m.group != nil || m.keyless { d.groupV2 = context }
            if m.reply {
                d.storyContext.authorAci = acis[m.src]
                d.storyContext.sentTimestamp = storyTime(m.group ?? m.src, m.src)
            }
            if m.delete { d.delete.targetSentTimestamp = t + 500_000 }
            return d
        }
        switch m.kind {
        case .message: c.dataMessage = data("text \(n)")
        case .update:
            var d = data("")
            if m.group != nil { d.groupV2.groupChange = Data([1]) } else { d.flags = ConversationState.profileKeyUpdateFlag }
            c.dataMessage = d
        case .edit:
            c.editMessage.targetSentTimestamp = t + 500_000   // never arrives: the edit waits for it
            c.editMessage.dataMessage = data("edit \(n)")
        case .story:
            c.storyMessage.textAttachment = LinkedClient.text("story \(n)")
            if m.group != nil || m.keyless { c.storyMessage.group = context }
        case .typing:
            c.typingMessage.timestamp = t
            c.typingMessage.action = .started
            if let g = m.group { c.typingMessage.groupID = groupKeys[g]!.groupId }
        case .receipt:
            c.receiptMessage.type = .delivery
            c.receiptMessage.timestamp = [t]
        case .call: c.callMessage.hangup.id = 1
        case .retry:
            c.decryptionErrorMessage = try DecryptionErrorMessage(originalMessageBytes: Data([0]), type: .senderKey, timestamp: t,
                                                                  originalSenderDeviceId: 5).serialize()
        case .sync:
            // A note to self, sent by our other device.
            c.syncMessage.sent.destinationServiceID = acis[0]
            c.syncMessage.sent.timestamp = t
            c.syncMessage.sent.message.timestamp = t
            c.syncMessage.sent.message.body = "note \(n)"
        case .none: c.nullMessage = Signalservice_NullMessage()
        }
        return c
    }

    func envelope(_ m: Msg, _ n: Int) -> Signalservice_Envelope {
        var e = Signalservice_Envelope()
        e.clientTimestamp = timestamp(n)
        e.serverTimestamp = timestamp(n)
        e.serverGuid = "e\(n)"
        e.story = m.storyFlag
        e.destinationServiceID = account.aci
        return e
    }

    /// The envelope as the server delivers it.
    func encrypted(_ m: Msg, _ n: Int, _ r: inout SplitMix, photos: [Signalservice_AttachmentPointer] = []) throws -> Data {
        var e = envelope(m, n)
        var message = try content(m, n, &r)
        if !photos.isEmpty { message.dataMessage.attachments = photos }
        let plain = try message.serializedData() + [0x80]
        let store = stores[m.src], ctx = NullContext()
        let from = try ProtocolAddress(name: acis[m.src], deviceId: 1)
        let inner = m.encrypted
            ? try signalEncrypt(message: plain, for: ours, localAddress: from, sessionStore: store, identityStore: store, context: ctx)
            : CiphertextMessage(try PlaintextContent(bytes: Data([0xC0]) + plain))
        if m.sealed {
            e.type = .unidentifiedSender
            let usmc = try UnidentifiedSenderMessageContent(inner, from: certificates[m.src], contentHint: .default, groupId: Data())
            e.content = try sealedSenderEncrypt(usmc, for: ours, identityStore: store, context: ctx)
        } else {
            e.type = inner.messageType == .preKey ? .prekeyMessage : inner.messageType == .plaintext ? .plaintextContent : .doubleRatchet
            e.sourceServiceID = acis[m.src]
            e.sourceDeviceID = 1
            e.content = inner.serialize()
        }
        return try e.serializedData()
    }

    // MARK: outcomes

    /// Where `m` (envelope `n`) was let in, by what it did; nil if it did nothing.
    func accepted(_ m: Msg, _ n: Int, _ events: [ReceiveEvent], _ db: Database) throws -> Int? {
        // Deletes and edits wait for a target that never comes, with the chat they were sent in.
        if m.kind == .edit || (m.kind == .message && m.delete) {
            let waiting = try Items.get(db, MessageModifiers.pendingKey, as: [PendingModifier].self) ?? []
            return waiting.first { $0.context.timestamp == timestamp(n) && $0.context.sender == acis[m.src] }.map { chats[$0.context.conversationId] ?? -1 }
        }
        return reported(m, n, events)
    }

    /// Where the events say it went (for a delete: anywhere).
    func reported(_ m: Msg, _ n: Int, _ events: [ReceiveEvent]) -> Int? {
        let t = timestamp(n), from = acis[m.src]
        for e in events {
            switch (m.kind, e) {
            case (.message, .other("modifier:\(t)", from)) where m.delete: return -1
            case (.message, .message(_, let c, from, _, t, _, _, _)): return chats[c] ?? -1
            case (.update, .groupContext(let key, _, _, _, from, t)): return groupKeys.first { $0.value.masterKey == key }?.key ?? -1
            case (.update, .other("profileKeyUpdate:\(t)", from)): return m.src
            case (.story, .story(_, let c, from, t)): return chats[c] ?? -1
            case (.typing, .typing(from, _, t, let g)): return g.map { g in groupKeys.first { $0.value.groupId == g }?.key ?? -1 } ?? m.src
            case (.receipt, .receipt(_, from, [t], _)): return m.src
            case (.call, .callMessage(let call)) where call.sender == from && call.timestamp == t: return m.src
            case (.retry, .decryptionErrorReported(from, _, t, _)): return m.src
            case (.sync, .sentTranscript(_, let c, _, t, _)): return chats[c] ?? -1
            default: continue
            }
        }
        return nil
    }

    /// The timestamps that have a delivery receipt queued.
    func receipts(_ db: Database) throws -> Set<UInt64> {
        Set(try String.fetchAll(db, sql: "SELECT data FROM jobs WHERE queueType = ?", arguments: [ConversationJob.queueType])
            .compactMap { try? JSONDecoder().decode(ConversationJob.self, from: Data($0.utf8)) }
            .filter { $0.type == .receipts }.flatMap { ($0.receipts ?? []).map(\.timestamp) })
    }
}

private struct Undo: Error {}

// The normal chat path in Verification/Receive/Receive/Effects.lean. Run dispatch in
// its own transaction so group refreshes and invalid envelopes unwind before inspection.
extension ReceiveConformanceTests {
    private enum Route: CaseIterable {
        case direct, sharing, blocked, number, plaintext, storyFlag
        case group, groupBlocked, removed, left, announcements, admin, terminated
        case unknown, behind, refreshed

        func setup(accepted: Bool, sealed: Bool) -> (Perms, Msg) {
            var p = Perms(), m = Msg()
            m.sealed = sealed
            switch self {
            case .direct: break
            case .sharing: p.shares = [1]
            case .blocked: p.blocked = [1]
            case .number: p.blockedNumbers = [1]
            case .plaintext: m.encrypted = false
            case .storyFlag: m.storyFlag = true
            default:
                m.group = 10
                m.rev = 2
                var group = Grp(rev: 2, members: [0, 1])
                switch self {
                case .groupBlocked: p.blockedGroups = [10]
                case .removed: group.members = [0]
                case .left: group.members = [1]
                case .announcements: group.announce = true
                case .admin: group.announce = true; group.admins = [1]
                case .terminated: group.terminated = true
                case .behind, .refreshed: group.rev = 1
                default: break
                }
                if self != .unknown { p.groups[10] = group }
            }
            if accepted { p.accepted = [m.group ?? m.src] }
            return (p, m)
        }
    }

    private enum Files: String, CaseIterable {
        case text, photos, document

        var pointers: [Signalservice_AttachmentPointer] {
            let count = self == .text ? 0 : self == .document ? 1 : 2
            return (0..<count).map { index in
                var pointer = Signalservice_AttachmentPointer()
                pointer.contentType = self == .photos ? "image/jpeg" : "application/pdf"
                pointer.cdnKey = "file-\(index)"
                pointer.cdnNumber = 3
                pointer.size = 128
                pointer.digest = Data(repeating: UInt8(index + 1), count: 32)
                pointer.key = Data(repeating: 3, count: 64)
                return pointer
            }
        }
    }

    private func seedEffects(_ world: World, _ p: Perms, _ m: Msg, muted: Bool,
                             settings: AttachmentPolicy.AutoDownload) throws -> Int {
        try world.write { db in
            try db.execute(sql: "DELETE FROM attachment_downloads")
            try db.execute(sql: "DELETE FROM message_attachments")
            try world.clear(db)
            try world.apply(p, db)
            try Items.set(db, "auto-download-attachment", settings)
            if muted, let chat = world.chats.first(where: { $0.value == (m.group ?? m.src) })?.key {
                try MessageStore.updateConversationJSON(db, conversationId: chat) { $0["muteExpiresAt"] = Int64.max }
            }
            return try Int.fetchOne(db, sql: "SELECT count(*) FROM messages") ?? 0
        }
    }

    /// Run the production dispatch writer once, then apply the events chosen
    /// by Lean. The driver reads every observable back from the database.
    fileprivate func lifecycleComparison() throws {
        let cases = (0..<64).map { n in
            let (p,m) = (n < 32 ? Route.direct : .blocked).setup(accepted: true, sealed: true)
            return (p, m, "\(p.code) | \(m.code) | \(n)")
        }
        let traces = try SystemOracle.replay(cases.map { $0.2 }, mode: "lifecycle")
        var random = SplitMix(s: 921)
        var sawVisible = false, sawExpired = false
        for n in cases.indices {
            let (p,m,_) = cases[n]
            let key = SignalCrypto.randomBytes(32)
            let world = try World(reopenKey: key)
            defer { world.close() }
            var database = world.db
            defer { if database !== world.db { try? database.pool.close() } }
            let receiver = MessageReceiver(account: world.account, database: world.db, trustRoots: [],
                                           parser: InProcessMessageParser(), groupRefresher: { _, _, _, _, _ in .retry })
            var settings = AttachmentPolicy.AutoDownload()
            settings.documents = n & 16 == 0
            _ = try seedEffects(world, p, m, muted: false, settings: settings)
            var content = try world.content(m, n, &random)
            content.dataMessage.attachments = Files.document.pointers
            let d = MessageReceiver.Decrypted(sender: world.acis[m.src], senderDevice: 1, content: content,
                sealed: m.sealed, groupId: nil, wasEncrypted: true)
            let base = MessageStore.now() + 60_000
            var now = base, message: String?, held: AttachmentDownloadJob?
            for entry in traces[n].split(separator: " ") {
                let pair = entry.split(separator: "=")
                try #require(pair.count == 2)
                switch pair[0] {
                case "receive":
                    try world.write { db in
                        let events = try receiver.dispatch(d, envelope: world.envelope(m, n), db, groupRefreshed: false)
                        for case let .message(id, _, _, _, _, _, _, _) in events { message = id }
                        if let message { try ConversationState.setMessageTimer(db, messageId: message, seconds: 2, startedAt: base) }
                        held = try AttachmentDownloads.next(db, limit: 1, prioritize: [], now: now).first
                    }
                case "publish":
                    if let held {
                        try database.pool.write { db in
                            try AttachmentDownloadManager.replace(db, job: held) { pointer in
                                var a = pointer
                                a.pending = false
                                a.path = "ready"
                                a.localKey = "fixture"
                                return a
                            }
                            try AttachmentDownloadManager.finish(db, job: held)
                        }
                    }
                case "mute":
                    try database.pool.write { db in
                        if let message, let chat = try String.fetchOne(db, sql: "SELECT conversationId FROM messages WHERE id = ?", arguments: [message]) {
                            try MessageStore.updateConversationJSON(db, conversationId: chat) { $0["muteExpiresAt"] = Int64.max }
                        }
                    }
                case "advance": now += 1999
                case "deadline": now += 1
                case "sweep": _ = try database.pool.write { try ConversationState.deleteExpired($0, now: now) }
                case "remove":
                    if let message { try database.pool.write { try DeleteForMe.deleteMessage($0, message) } }
                case "reopen":
                    try database.pool.close()
                    database = try SignalDatabase(url: world.databaseURL, key: key)
                default: throw SystemLifecycleTests.Failure.badEvent
                }
                let actual = try database.pool.read { db in
                    let id = try String.fetchOne(db, sql: "SELECT id FROM messages WHERE sent_at = ?", arguments: [Int64(world.timestamp(n))])
                    #expect(id == nil || id == message)
                    let notify = try id.flatMap { try NotificationPolicy.pending(db, messageId: $0, ourAci: world.account.aci, now: now) } != nil
                    let queued = try AttachmentDownloads.count(db) > 0
                    let file = try Int.fetchOne(db, sql: "SELECT count(*) FROM message_attachments WHERE path = 'ready'") == 1
                    let visible = try MediaAvailability.permits(db, path: "ready", messageId: message, now: now)
                    return [id != nil, notify, queued, file, visible].map { $0 ? "1" : "0" }.joined()
                }
                sawVisible = sawVisible || actual.hasSuffix("11")
                sawExpired = sawExpired || (pair[0] == "deadline" && actual == "10010")
                try #require(actual == String(pair[1]), "case \(n) after \(entry), Swift \(actual)")
            }
        }
        #expect(sawVisible && sawExpired)
    }

    @Test func committedEffects() throws {
        let world = try World()
        defer { world.close() }
        let receiver = MessageReceiver(account: world.account, database: world.db, trustRoots: [], parser: InProcessMessageParser(),
                                       groupRefresher: { _, _, _, _, _ in .retry })
        var random = SplitMix(s: 73)
        var lines: [String] = [], actual: [String] = []
        for route in Route.allCases {
            for mask in 0..<32 {
                let (p, m) = route.setup(accepted: mask & 1 != 0, sealed: mask & 2 != 0)
                let muted = mask & 4 != 0, refreshed = route == .refreshed
                var settings = AttachmentPolicy.AutoDownload()
                settings.photos = mask & 8 != 0
                settings.documents = mask & 16 != 0
                let options = [refreshed, settings.photos, settings.documents, muted].map { $0 ? "1" : "0" }
                for files in Files.allCases {
                    let n = lines.count
                    lines.append("\(p.code) | \(m.code) | \(options.joined(separator: " ")) \(files.rawValue)")
                    let seedCount = try seedEffects(world, p, m, muted: muted, settings: settings)
                    var content = try world.content(m, n, &random)
                    content.dataMessage.attachments = files.pointers
                    let d = MessageReceiver.Decrypted(sender: world.acis[m.src], senderDevice: 1, content: content,
                        sealed: m.sealed, groupId: nil, wasEncrypted: m.encrypted)
                    let envelope = world.envelope(m, n)
                    var events: [ReceiveEvent] = []
                    var verdict = "drop"
                    do {
                        events = try world.write { try receiver.dispatch(d, envelope: envelope, $0, groupRefreshed: refreshed) }
                    } catch let request as GroupRefreshNeeded {
                        let group = try #require(world.groupKeys.first { $0.value.masterKey == request.masterKey }?.key)
                        verdict = "refresh:\(group)"
                    } catch ReceiveError.invalidEnvelope {
                        verdict = "invalid"
                    }
                    let observation = try world.read { db in
                        try committedObservation(db, world, n, seedCount, events, verdict)
                    }
                    actual.append(observation)
                }
            }
        }
        let expected = try ReceiveOracle.call("effects", lines)
        try #require(lines.count == 1536 && expected.count == lines.count && actual.count == lines.count)
        let mismatches = lines.indices.filter { actual[$0] != expected[$0] }
        for i in mismatches.prefix(3) {
            Issue.record("disagree \(lines[i]): model \(expected[i]) | Swift \(actual[i])")
        }
        #expect(mismatches.isEmpty, "\(mismatches.count) out of \(lines.count) cases disagree")
    }

    /// Two photos arrive while the stored group is a revision behind. Change the
    /// permissions before letting the refresh finish or restarting a deferred receiver.
    @Test func delayedEffects() async throws {
        let world = try World()
        defer { world.close() }
        var random = SplitMix(s: 174)
        var lines: [String] = [], actual: [String] = []
        for route in [Route.group, .groupBlocked, .removed, .left, .announcements, .admin, .terminated] {
            for mask in 0..<32 {
                let sealed = mask & 1 != 0, restart = mask & 2 != 0, accepted = mask & 4 != 0
                let muted = mask & 8 != 0, photos = mask & 16 != 0
                let (initial, message) = Route.behind.setup(accepted: !accepted, sealed: sealed)
                let (final, _) = route.setup(accepted: accepted, sealed: sealed)
                let n = lines.count
                let options = [restart, muted, photos].map { $0 ? "1" : "0" }.joined(separator: " ")
                lines.append("\(initial.code) | \(final.code) | \(message.code) | \(options)")
                var initialSettings = AttachmentPolicy.AutoDownload()
                initialSettings.photos = !photos
                let seed = try seedEffects(world, initial, message, muted: false, settings: initialSettings)
                let pipeline = Pipeline(world)
                pipeline.deliver(try world.encrypted(message, n, &random, photos: Files.photos.pointers))
                let waiting = try await pipeline.waitingFor()
                try #require(waiting == 10)
                let firstEvents = await pipeline.reported()
                let paused = try world.read { db in
                    try #require(try Int.fetchOne(db, sql: "SELECT count(*) FROM unprocessed") == 1)
                    return try committedObservation(db, world, n, seed, firstEvents, "refresh:10")
                }
                if restart { try await pipeline.answer(.retry) }
                try world.write { db in
                    try world.apply(final, db)
                    let group = try #require(world.chats.first { $0.value == 10 }?.key)
                    if muted { try MessageStore.updateConversationJSON(db, conversationId: group) { $0["muteExpiresAt"] = Int64.max } }
                    var setting = AttachmentPolicy.AutoDownload()
                    setting.photos = photos
                    try Items.set(db, "auto-download-attachment", setting)
                }
                if restart { pipeline.restart() } else { try await pipeline.answer(.done) }
                let events = await pipeline.reported()
                let committed = try world.read { db in
                    try #require(try Int.fetchOne(db, sql: "SELECT count(*) FROM unprocessed") == 0)
                    return try committedObservation(db, world, n, seed, events, "drop")
                }
                pipeline.restart()
                let repeated = await pipeline.reported()
                let repeats = repeated.filter { if case .message = $0 { return true }; return false }.count
                // Re-read durable effects with the original event, counting fresh events independently.
                let after = try world.read { try committedObservation($0, world, n, seed, events, "drop") }
                try #require(after == committed)
                actual.append("\(paused) / \(committed) / \(repeats)")
            }
        }
        let expected = try ReceiveOracle.call("delayed", lines)
        try #require(lines.count == 224 && expected.count == lines.count && actual.count == lines.count)
        compare(lines, model: expected, swift: actual)
    }

    private func committedObservation(_ db: Database, _ world: World, _ n: Int, _ seedCount: Int,
                                      _ events: [ReceiveEvent], _ outcome: String) throws -> String {
        let time = world.timestamp(n)
        let rows = try Row.fetchAll(db, sql: "SELECT id, conversationId, sourceServiceId, type FROM messages WHERE sent_at = ?",
                                    arguments: [Int64(time)])
        try #require(rows.count <= 1)
        let count = try Int.fetchOne(db, sql: "SELECT count(*) FROM messages")
        #expect(count == seedCount + rows.count)
        let id: String? = rows.first?["id"]
        let conversation: String? = rows.first?["conversationId"]
        let chat = conversation.map { String(world.chats[$0] ?? -1) } ?? "-"
        var notify = 0
        if let id {
            #expect(rows.first?["type"] as String? == "incoming")
            #expect(rows.first?["sourceServiceId"] as String? == world.acis[1])
            if let pending = try NotificationPolicy.pending(db, messageId: id, ourAci: world.account.aci) {
                #expect(pending.messageId == id && pending.conversationId == conversation && pending.sentAt == time)
                notify = 1
            }
        }
        var reported: [String] = []
        for event in events {
            if case let .message(messageId, c, sender, _, timestamp, _, _, _) = event {
                #expect(messageId == id && c == conversation && sender == world.acis[1] && timestamp == time)
                reported.append(String(world.chats[c] ?? -1))
            }
        }
        try #require(reported.count <= 1)
        let eventChat = reported.first ?? "-"
        let jobs = try String.fetchAll(db, sql: "SELECT data FROM jobs WHERE queueType = ?", arguments: [ConversationJob.queueType])
            .map { try JSONDecoder().decode(ConversationJob.self, from: Data($0.utf8)) }
        var receipts = 0
        for job in jobs where job.type == .receipts {
            #expect(job.receiptsType == .delivery)
            let targets = try #require(job.receipts)
            #expect(targets.count == 1)
            for target in targets {
                #expect(target.messageId == id && target.conversationId == conversation)
                #expect(target.senderAci == world.acis[1] && target.timestamp == time)
                receipts += 1
            }
        }
        let files = try String.fetchAll(db, sql: "SELECT messageId FROM message_attachments")
        let downloads = try Row.fetchAll(db, sql: "SELECT messageId, attachmentSignature FROM attachment_downloads")
        #expect(files.allSatisfy { $0 == id })
        #expect(downloads.allSatisfy { ($0["messageId"] as String) == id })
        let pointers = try id.map { try MessageAttachments.fetch(db, messageId: $0).map(\.1) } ?? []
        let pending = pointers.filter { $0.pending == true }
        #expect(pointers.count == files.count)
        #expect(pending.map(\.signature).sorted() == downloads.map { $0["attachmentSignature"] as String }.sorted())
        let verdict = reported.isEmpty ? outcome : "accept:\(eventChat):\(receipts)"
        return "\(verdict) \(chat) \(eventChat) \(receipts) \(notify) \(files.count) \(pending.count) \(downloads.count)"
    }
}

@Suite(.enabled(if: SystemOracle.available, "build the oracle: Tools/verify-system.sh"))
struct SystemLifecycleTests {
    enum Failure: Error { case badEvent }
    @Test func generatedLifecycle() throws { try ReceiveConformanceTests().lifecycleComparison() }
}

/// The receiver under test, its group server and its clock.
private final class Pipeline {
    let world: World
    private(set) var receiver: MessageReceiver
    private var events: AsyncStream<ReceiveEvent>.Iterator
    private var gate: Gate
    private var markers = 0

    /// The group server: holds each question until it is answered. A gate that was left behind by a
    /// restart never answers.
    final class Gate: Sendable {
        let asked = Mutex<[Data]>([])
        let answers: AsyncStream<GroupRefreshOutcome>, answer: AsyncStream<GroupRefreshOutcome>.Continuation
        let timers = Mutex<[(id: String, run: @Sendable () -> Void)]>([])
        init() { (answers, answer) = AsyncStream.makeStream() }
        func ask(_ key: Data) async -> GroupRefreshOutcome {
            asked.withLock { $0.append(key) }
            var i = answers.makeAsyncIterator()
            return await i.next() ?? .retry
        }
    }

    init(_ world: World) {
        self.world = world
        (receiver, gate) = Self.make(world)
        events = receiver.events.makeAsyncIterator()
    }

    private static func make(_ w: World) -> (MessageReceiver, Gate) {
        let gate = Gate()
        return (MessageReceiver(account: w.account, database: w.db, trustRoots: [w.trust.publicKey], parser: InProcessMessageParser(), jobs: nil,
                                groupRefresher: { key, _, _, _, _ in await gate.ask(key) },
                                afterWait: { id, _, run in gate.timers.withLock { $0.append((id, run)) } }), gate)
    }

    /// The group a refresh is running for, once it has asked.
    func waitingFor() async throws -> Int? {
        guard receiver.groupPause.withLock({ $0 }) else { return nil }
        for _ in 0..<60_000 {
            if let key = gate.asked.withLock({ $0.last }) { return world.groupKeys.first { $0.value.masterKey == key }?.key ?? -1 }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw HarnessError(description: "the group was never asked about")
    }

    func deliver(_ bytes: Data) { receiver.queue.sync { receiver.handleIncoming(bytes, serverDeliveryTimestamp: 0, sendAck: {}) } }

    func answer(_ outcome: GroupRefreshOutcome) async throws {
        gate.asked.withLock { $0 = [] }
        gate.answer.yield(outcome)
        // Until the cache has been gone through again: the pause ends, or another begins.
        for _ in 0..<60_000 {
            if !receiver.groupPause.withLock({ $0 }) || !gate.asked.withLock({ $0.isEmpty }) { return receiver.queue.sync {} }
            try await Task.sleep(for: .milliseconds(1))
        }
        throw HarnessError(description: "the refresh never ended")
    }

    var deferred: [String] { gate.timers.withLock { $0.map(\.id) } }

    func wake(_ id: String) {
        guard let run = gate.timers.withLock({ ts in ts.firstIndex { $0.id == id }.map { ts.remove(at: $0).run } }) else { return }
        receiver.queue.sync(execute: run)
    }

    func restart() {
        (receiver, gate) = Self.make(world)
        events = receiver.events.makeAsyncIterator()
        abandoned.append(gate)
        receiver.queue.sync { receiver.processCachedNow() }
    }
    /// Kept, so that their questions stay unanswered.
    private var abandoned: [Gate] = []

    /// What was reported since the last time.
    func reported() async -> [ReceiveEvent] {
        markers += 1
        let marker = "rig:\(markers)"
        receiver.emit(.other(kind: marker, sender: ""))
        var out: [ReceiveEvent] = []
        while let e = await events.next() {
            if case .other(marker, _) = e { break }
            out.append(e)
        }
        return out
    }
}

@Suite(.serialized, .enabled(if: ReceiveOracle.available, "build the oracle: Tools/verify-receive.sh, or lake build in Verification/Receive"))
struct ReceiveConformanceTests {
    static var count: Int { ProcessInfo.processInfo.environment["SEREIN_RECEIVE_CASES"].flatMap { Int($0) } ?? 1500 }

    @Test func decisions() throws {
        let world = try World()
        defer { world.close() }
        let receiver = MessageReceiver(account: world.account, database: world.db, trustRoots: [], parser: InProcessMessageParser(),
                                       groupRefresher: { _, _, _, _, _ in .retry })
        var r = SplitMix(s: 61)
        var lines: [String] = [], swift: [String] = []
        for n in 0..<Self.count {
            let p = Perms.random(&r), m = Msg.random(&r), refreshed = r.coin()
            let content = try world.content(m, n, &r), envelope = world.envelope(m, n)
            let d = MessageReceiver.Decrypted(sender: world.acis[m.src], senderDevice: 1, content: content, sealed: m.sealed, groupId: nil,
                                              wasEncrypted: m.encrypted)
            var verdict = ""
            do {
                try world.db.pool.write { db in
                    try world.apply(p, db)
                    do {
                        let events = try receiver.dispatch(d, envelope: envelope, db, groupRefreshed: refreshed)
                        if let chat = try world.accepted(m, n, events, db) {
                            verdict = "accept:\(chat):\(try world.receipts(db).contains(world.timestamp(n)) ? 1 : 0)"
                        } else { verdict = "drop" }
                    } catch let needed as GroupRefreshNeeded {
                        verdict = "refresh:\(world.groupKeys.first { $0.value.masterKey == needed.masterKey }?.key ?? -1)"
                    } catch { verdict = "invalid" }
                    throw Undo()
                }
            } catch is Undo {}
            lines.append("\(p.code) | \(m.code) | \(refreshed ? 1 : 0)")
            swift.append(verdict)
        }
        for kind in ["accept", "drop", "refresh", "invalid"] { #expect(swift.contains { $0.hasPrefix(kind) }) }
        compare(lines, model: try ReceiveOracle.call("judge", lines), swift: swift)
    }

    @Test func runs() async throws {
        let world = try World()
        defer { world.close() }
        var r = SplitMix(s: 67)
        var lines: [String] = [], swift: [String] = []
        var number = 0
        for _ in 0..<max(1, Self.count / 15) {
            var perms = Perms.random(&r)
            try world.write { db in
                try world.clear(db)
                try world.apply(perms, db)
            }
            let pipeline = Pipeline(world)
            let first = number
            let start = perms.code
            var sent: [Msg] = []
            var commands: [String] = [], trail: [String] = [], order: [Int] = []
            var ends: [Int: String] = [:]
            var open: Set<Int> = []
            // In some runs the group server is down nearly all the time.
            let outage = r.coin(4)
            for _ in 0..<(outage ? 45 : 30) {
                let waiting = try await pipeline.waitingFor()
                let asleep = pipeline.deferred
                switch r.below(10) {
                case 0..<(outage ? 5 : 3) where waiting != nil:
                    if outage ? !r.coin(8) : r.coin(3) {
                        commands.append("x")
                        try await pipeline.answer(.retry)
                    } else {
                        // Often the revision the message named; sometimes the server has another.
                        perms.groups[waiting!] = Grp.random(&r)
                        commands.append("r \(Grp.code(perms.groups[waiting!]))")
                        try world.write { try world.apply(perms, $0) }
                        try await pipeline.answer(.done)
                    }
                case (outage ? 5 : 3)..<(outage ? 8 : 4) where waiting == nil && !asleep.isEmpty:
                    let id = asleep[r.below(asleep.count)]
                    let guid = try world.read { try String.fetchOne($0, sql: "SELECT serverGuid FROM unprocessed WHERE id = ?", arguments: [id]) }
                    commands.append("w \((guid.flatMap { Int($0.dropFirst()) } ?? first) - first)")
                    pipeline.wake(id)
                case 4 where r.coin(3):
                    commands.append("s")
                    pipeline.restart()
                case 5..<8:
                    perms.change(&r)
                    commands.append("p \(perms.code)")
                    try world.write { try world.apply(perms, $0) }
                default:
                    let m = Msg.random(&r)
                    commands.append("a \(m.code)")
                    sent.append(m)
                    open.insert(number)
                    let bytes = try world.encrypted(m, number, &r)
                    number += 1
                    pipeline.deliver(bytes)
                }
                // What is left, and what became of the others.
                let events = await pipeline.reported()
                let running = try await pipeline.waitingFor()
                let (left, ended) = try world.read { db in
                    let left = try Row.fetchAll(db, sql: "SELECT serverGuid, attempts FROM unprocessed ORDER BY receivedAtCounter")
                        .map { (Int(($0["serverGuid"] as String).dropFirst())!, $0["attempts"] as Int) }
                    let receipts = try world.receipts(db)
                    var ended: [Int: String] = [:]
                    for n in open.subtracting(left.map(\.0)) {
                        let failed = events.contains { if case .failed("e\(n)", _) = $0 { true } else { false } }
                        let chat = try world.accepted(sent[n - first], n, events, db)
                        ended[n] = failed ? "invalid" : chat.map { "accept:\($0):\(receipts.contains(world.timestamp(n)) ? 1 : 0)" } ?? "drop"
                    }
                    return (left, ended)
                }
                for e in events {
                    for (n, v) in ended where v.hasPrefix("accept") && !order.contains(n - first) && world.reported(sent[n - first], n, [e]) != nil {
                        order.append(n - first)
                    }
                }
                ends.merge(ended) { a, _ in a }
                open.subtract(ended.keys)
                let pause = running.map { "!\($0)" } ?? ""
                trail.append((left.isEmpty ? "-" : left.map { "\($0.0 - first):\($0.1)" }.joined(separator: ",")) + pause)
            }
            lines.append("\(start) | \(commands.joined(separator: " ; "))")
            let done = ends.sorted { $0.key < $1.key }.map { "\($0.key - first)=\($0.value)" }
            swift.append("\(trail.joined(separator: " ")) | \(done.isEmpty ? "-" : done.joined(separator: ",")) | \(order.isEmpty ? "-" : order.map(String.init).joined(separator: ","))")
        }
        // The runs got to what they are for: groups given up on, every verdict, receipts.
        let all = swift.joined(separator: "\n")
        for seen in [":5", "=accept:10:0", "=accept:1:1", "=drop", "=invalid", "!10"] { #expect(all.contains(seen), "no run had \(seen)") }
        compare(lines, model: try ReceiveOracle.call("run", lines), swift: swift)
    }
}
