// 1:1 send pipeline (port of Desktop OutgoingMessage.preload.ts + getKeysForServiceId):
//
//   Content ─► pad ─► for each device with a session { signalEncrypt ─► sealedSenderEncrypt? }
//           ─► PUT v1/messages/<serviceId>   (sealed: unauthenticated socket + Unidentified-Access-Key)
//   409 mismatched devices: archive sessions of extra devices, fetch pre-key bundles of missing ones, retry
//   410 stale devices:      archive their sessions, fetch fresh bundles, retry
//   401 on a sealed send:   retry unsealed (authenticated)
//   no sessions at all:     fetch v2/keys/<serviceId>/* and process every bundle
//   untrusted identity:     (key changed and not approved, or marked unverified) nothing is sent;
//                           the key goes on record with its notice, SendError.untrustedIdentities
//
// Encryption of all devices runs in one write transaction (session state advances
// atomically). Successful sends are recorded in the send log.

import Foundation
import PolicyCore
import GRDB
import LibSignalClient
import SignalProtos
import SwiftProtobuf

public enum SendError: Error, Equatable {
    case unregistered(String)
    /// The identity keys of these recipients are not trusted for sending: changed and not yet
    /// approved, or marked unverified (upstream OutgoingIdentityKeyError). Nothing was sent to
    /// them; `Messenger.approveIdentities` followed by a retry sends it.
    case untrustedIdentities([String])
    /// Our own signed pre-key or last-resort key is more than two weeks old and could not be
    /// replaced (upstream "Keys still out of date after update").
    case keysOutOfDate
    case deviceMismatchUnresolved(String)
    case invalidKeysResponse(String)
    /// A group payload addressed to someone who is no longer a member: refused at submission
    /// (the membership changed after the send chose its recipients).
    case notAMember(String)
}

public typealias ContentHint = UnidentifiedSenderMessageContent.ContentHint

public struct OutgoingPayload: Sendable {
    public var content: Signalservice_Content
    public var timestamp: UInt64
    public var contentHint: ContentHint
    public var urgent: Bool
    public var online: Bool
    /// A story or story reply: sent sealed with `story=true`, which needs no access key.
    public var story: Bool
    /// A serialized PlaintextContent to send *instead of* encrypting `content`: only a retry
    /// request (DecryptionErrorMessage) goes out this way, when the session may be the problem.
    public var plaintextContent: Data?
    /// The group the message belongs to (sealed sender's group id), if any.
    public var groupId = Data()
    var resendAuthorization: SendLog.Authorization? = nil
    var media: UploadGrant? = nil
    var delivery: DeliveryCheck? = nil

    // Sent transcripts copy the original payload to linked devices. They
    // can carry several keys and must never use a remote or group route.
    var hasTranscriptProfileKey: Bool {
        guard case .syncMessage(let sync)? = content.content,
              case .sent(let sent)? = sync.content else { return false }
        return sent.message.hasProfileKey || sent.editMessage.dataMessage.hasProfileKey || sent.storyMessage.hasProfileKey
    }

    var attachedProfileKey: Data? {
        switch content.content {
        case .dataMessage(let m): return m.hasProfileKey ? m.profileKey : nil
        case .editMessage(let e): return e.dataMessage.hasProfileKey ? e.dataMessage.profileKey : nil
        case .storyMessage(let s): return s.hasProfileKey ? s.profileKey : nil
        default: return nil
        }
    }

    mutating func omitProfileKey() {
        switch content.content {
        case .dataMessage: content.dataMessage.clearProfileKey()
        case .editMessage: content.editMessage.dataMessage.clearProfileKey()
        case .storyMessage: content.storyMessage.clearProfileKey()
        default: break
        }
    }

    public init(content: Signalservice_Content, timestamp: UInt64, contentHint: ContentHint = .resendable, urgent: Bool = true, online: Bool = false,
                story: Bool = false) {
        self.story = story
        self.content = content
        self.timestamp = timestamp
        self.contentHint = contentHint
        self.urgent = urgent
        self.online = online
    }

    /// A delete for everyone, its transcript, or our phone's recipient update after one: it
    /// follows the removal of the messages it names and carries none of their content, so it is
    /// still sent once they are gone (deleting a story removes it here first, then sends the
    /// deletes). Nothing else qualifies: a delete that also carries a body, attachments or any
    /// other field does not.
    var onlyRetracts: Bool {
        switch content.content {
        case .dataMessage(let m)?: return Self.onlyDeletes(m)
        case .syncMessage(let sync)?:
            guard case .sent(let sent)? = sync.content, !sent.hasStoryMessage, !sent.hasEditMessage else { return false }
            return sent.hasMessage ? Self.onlyDeletes(sent.message) : sent.isRecipientUpdate
        default: return false
        }
    }

    /// A group update (`sendGroupUpdate`): the group context (with its change) and the fields
    /// every message has, nothing else. It also reaches accounts the change removes.
    var isGroupUpdateOnly: Bool {
        guard case .dataMessage(let m)? = content.content, m.hasGroupV2 else { return false }
        var bare = Signalservice_DataMessage()
        if m.hasTimestamp { bare.timestamp = m.timestamp }
        if m.hasProfileKey { bare.profileKey = m.profileKey }
        bare.groupV2 = m.groupV2
        return bare == m
    }

    /// A DataMessage that only deletes: a delete (or an admin delete) and the fields every
    /// message has (timestamp, profile key, group context), and nothing else.
    static func onlyDeletes(_ m: Signalservice_DataMessage) -> Bool {
        guard m.hasDelete || m.hasAdminDelete else { return false }
        var bare = Signalservice_DataMessage()
        if m.hasTimestamp { bare.timestamp = m.timestamp }
        if m.hasProfileKey { bare.profileKey = m.profileKey }
        if m.hasGroupV2 { bare.groupV2 = m.groupV2 }
        if m.hasDelete { bare.delete = m.delete }
        if m.hasAdminDelete { bare.adminDelete = m.adminDelete }
        return bare == m
    }
}

public struct SendResult: Sendable, Equatable {
    public var serviceId: String
    public var devices: [UInt32]
    public var sealed: Bool
}

public final class MessageSender: Sendable {
    let account: Account
    let database: SignalDatabase
    let socket: SocketManager
    public let certificates: SenderCertificates
    let maxAttempts = 4

    private let beforeSubmission: (@Sendable () async -> Void)?

    public convenience init(account: Account, database: SignalDatabase, socket: SocketManager, trustRoots: [PublicKey]) {
        self.init(account: account, database: database, socket: socket, trustRoots: trustRoots, beforeSubmission: nil)
    }

    /// Tests can hold the real send after encryption, before the transport's authorization.
    init(account: Account, database: SignalDatabase, socket: SocketManager, trustRoots: [PublicKey],
         beforeSubmission: (@Sendable () async -> Void)?) {
        self.beforeSubmission = beforeSubmission
        self.account = account
        self.database = database
        self.socket = socket
        certificates = SenderCertificates(account: account, database: database, socket: socket, trustRoots: trustRoots)
    }

    var store: ProtocolStore { account.aciStore() }

    /// The group's members as committed here (the local group state).
    static func currentMembers(_ db: Database, groupId: Data) throws -> Set<String> {
        Set(try GroupStore.find(db, groupId: groupId)?.state?.membersV2.map(\.aci) ?? [])
    }

    /// Whether we blocked this contact, by service id or by number; a reserved id is never sent to.
    static func isBlocked(_ db: Database, serviceId: String) throws -> Bool {
        if StorageLocal.isReserved(serviceId) { return true }
        return try BlockedList.contains(db, contact: serviceId)
    }

    static func mayShareProfile(_ db: Database, peer: String, owner: Bool = true, key: Bool = true) throws -> Bool {
        guard let json = try String.fetchOne(db, sql: "SELECT json FROM conversations WHERE type = 'private' AND serviceId = ?",
                                             arguments: [peer]) else { return false }
        let state = try MessageStore.jsonObject(json)
        return try PolicyAdapter.profile(owner: owner, key: key, sharing: state["profileSharing"] as? Bool,
                                         blocked: isBlocked(db, serviceId: peer), hidden: state["removalStage"] != nil)
    }

    static func authorizeProfile(_ db: Database, peer: String, account: Account, key: Data) throws {
        guard let active = try Account.load(db)?.profileKey,
              try mayShareProfile(db, peer: peer, owner: account.ownsCurrentLink(db), key: SignalCrypto.constantTimeEqual(key, active))
        else { throw JobError.permanent("profile permission changed") }
    }

    struct SenderKeyAuthorization: Sendable {
        let conversationId: String
        let generation: String
        var endorsements: GroupSendEndorsements.State? = nil
        var identities: [String: Data] = [:]
    }

    static func groupSharesProfile(_ db: Database, groupId: Data, account: Account, key: Data) throws -> Bool {
        guard try account.ownsCurrentLink(db), let active = try Account.load(db)?.profileKey,
              SignalCrypto.constantTimeEqual(active, key),
              let group = try GroupStore.find(db, groupId: groupId), !group.left,
              let state = group.state, !state.terminated, state.isMember(account.aci)
        else { return false }
        return try Bool.fetchOne(db, sql: "SELECT json_extract(json, '$.profileSharing') FROM conversations WHERE id = ?",
                                 arguments: [group.conversationId]) == true
    }

    /// Redact an optional key before serialization. A dedicated key update
    /// and a replay must instead be refused if their grant has expired.
    func preparingProfile(_ payload: OutgoingPayload, to peer: String?) async throws -> OutgoingPayload {
        guard !payload.hasTranscriptProfileKey || peer == account.aci else {
            throw JobError.permanent("profile transcript requires a linked device")
        }
        guard let key = payload.attachedProfileKey, peer != account.aci else { return payload }
        let permitted = try await database.pool.read { db in
            if !payload.groupId.isEmpty {
                return try Self.groupSharesProfile(db, groupId: payload.groupId, account: self.account, key: key)
            }
            guard let peer else { return false }
            return (try? Self.authorizeProfile(db, peer: peer, account: self.account, key: key)) != nil
        }
        switch PolicyAdapter.profileAction(permitted: permitted, replay: payload.resendAuthorization != nil,
            required: payload.content.dataMessage.flags & ConversationState.profileKeyUpdateFlag != 0) {
        case .include: return payload
        case .refuse: throw JobError.permanent("profile permission changed")
        case .redact:
            var redacted = payload
            redacted.omitProfileKey()
            return redacted
        }
    }

    /// Re-evaluated after connection setup, immediately before transport submission.
    /// Blocking a contact does not block shared group conversations; those have their own block state.
    /// `messageIds` must still exist, unerased, unless the payload only retracts them. A group
    /// payload goes only to current members (`serviceId`, or every one of `recipients` for a
    /// multi-recipient send), unless it is a group update, which also reaches those it removes.
    func authorization(to serviceId: String?, groupId: Data, messageIds: [String], retracting: Bool = false, groupUpdate: Bool = false,
                       recipients: [String] = [], senderKey: SenderKeyAuthorization? = nil, encryptedIdentity: Data? = nil,
                       resend: SendLog.Authorization? = nil, resendTargets: [UInt32]? = nil,
                       profileKey: Data? = nil, media: UploadGrant? = nil, delivery: DeliveryCheck? = nil) -> @Sendable () throws -> Void {
        { [database, account] in
            try database.pool.read { db in
                try delivery?.validate(db, account: account, ids: messageIds, groupId: groupId,
                                       targets: recipients + [serviceId].compactMap { $0 })
                try media?.validate(db, owner: Account.Registration(account), ids: messageIds, groupId: groupId,
                                    targets: recipients + [serviceId].compactMap { $0 })
                if !groupId.isEmpty {
                    if try BlockedList.groups.blockedAt(db, groupId.base64EncodedString()).blocked {
                        throw JobError.permanent("group blocked")
                    }
                    if let profileKey, try !Self.groupSharesProfile(db, groupId: groupId, account: account, key: profileKey) {
                        throw JobError.permanent("group profile permission changed")
                    }
                    if !groupUpdate || resend != nil || profileKey != nil {
                        let members = try Self.currentMembers(db, groupId: groupId)
                        for r in recipients + [serviceId].compactMap({ $0 }) where r != account.aci && !members.contains(r) {
                            throw SendError.notAMember(r)
                        }
                    }
                } else if let serviceId, serviceId != account.aci {
                    if try Self.isBlocked(db, serviceId: serviceId) { throw JobError.permanent("recipient blocked") }
                    if let profileKey { try Self.authorizeProfile(db, peer: serviceId, account: account, key: profileKey) }
                }
                if let resend {
                    guard serviceId == resend.requester, groupId == resend.payload.groupId,
                          messageIds == resend.payload.messageIds else { throw JobError.permanent("resend context changed") }
                    try SendLog.authorize(db, resend, ourAci: account.aci, targets: resendTargets)
                    if resend.payload.story, groupId.isEmpty {
                        let content = try Signalservice_Content(serializedBytes: resend.payload.proto)
                        guard case .storyMessage(let story)? = content.content else { throw JobError.permanent("missing story") }
                        guard !story.hasProfileKey || story.profileKey == account.profileKey else {
                            throw JobError.permanent("story profile changed")
                        }
                        let plans = try messageIds.compactMap { id -> (id: String, list: String)? in
                            guard let list = try String.fetchOne(db, sql: "SELECT storyDistributionListId FROM messages WHERE id = ? AND sent_at = ?",
                                                                 arguments: [id, resend.payload.timestamp]) else { return nil }
                            return (id, list)
                        }
                        try StoryDistributionLists.authorizeStory(db, account: account, recipient: resend.requester, plans: plans,
                                                                  replies: story.allowsReplies)
                    }
                }
                if let encryptedIdentity, let serviceId, serviceId != account.aci {
                    guard let current = try ProtocolStore.identityRow(db, serviceId: serviceId)?.key,
                          try PolicyAdapter.submitIdentity(sameKey: SignalCrypto.constantTimeEqual(current, encryptedIdentity),
                              needsApproval: ProtocolStore.needsApproval(db, serviceId: serviceId), blocked: false) == .allow else {
                        throw SendError.untrustedIdentities([serviceId])
                    }
                }
                if let senderKey {
                    for (peer, identity) in senderKey.identities {
                        guard try PolicyAdapter.submitIdentity(sameKey: ProtocolStore.identityRow(db, serviceId: peer)?.key == identity,
                            needsApproval: ProtocolStore.needsApproval(db, serviceId: peer),
                            blocked: Self.isBlocked(db, serviceId: peer)) == .allow else { throw SendError.untrustedIdentities([peer]) }
                    }
                    try senderKey.endorsements?.authorize(db, for: Set(recipients), group: groupId, account: account)
                    try GroupSender.authorizeSenderKey(db, conversationId: senderKey.conversationId,
                                                       generation: senderKey.generation, groupId: groupId)
                }
                for id in messageIds where !retracting {
                    guard let json = try String.fetchOne(db, sql: "SELECT json FROM messages WHERE id = ?", arguments: [id]),
                          try MessageStore.jsonObject(json)["isErased"] as? Bool != true else {
                        throw JobError.permanent("message removed")
                    }
                }
            }
        }
    }

    // MARK: send

    /// Sends `payload` to every device of `serviceId` (for our own ACI: every other device).
    /// Sealed sender is used when the recipient's access key is known, unless `sealed` is false.
    @discardableResult
    public func send(_ payload: OutgoingPayload, to serviceId: String, sealed allowSealed: Bool = true, messageIds: [String] = [],
                     logged: Bool = true, scope: (@Sendable () throws -> Void)? = nil) async throws -> SendResult {
        try scope?()
        let payload = try await preparingProfile(payload, to: serviceId)
        if case .transcript(let snapshot)? = payload.delivery {
            guard payload.content.syncMessage.sent == snapshot.sent, payload.timestamp == snapshot.plan.timestamp else {
                throw JobError.permanent("transcript payload changed")
            }
        }
        let keyUpdate = payload.attachedProfileKey
        let authorize = authorization(to: serviceId, groupId: payload.groupId, messageIds: messageIds, retracting: payload.onlyRetracts,
                                      groupUpdate: payload.isGroupUpdateOnly, resend: payload.resendAuthorization, profileKey: keyUpdate,
                                      media: payload.media, delivery: payload.delivery)
        try authorize()
        try await PreKeyMaintenance(account: account, database: database, socket: socket).ensureKeysCurrent()
        let isSelf = serviceId == account.aci
        var accessKey: Data? = nil
        let storySend = payload.story && !isSelf
        if allowSealed && !isSelf && !storySend { accessKey = try await database.pool.read { db in try Self.accessKey(db, serviceId: serviceId) } }
        var certificate: SenderCertificate? = accessKey == nil && !storySend ? nil : try await certificates.current()
        let proto = try payload.content.serializedBytes() as Data
        let padded = Self.pad(proto)

        var fetchedAll = false
        for _ in 0..<maxAttempts {
            var devices = try await database.pool.read { db in try self.activeDevices(db, serviceId: serviceId) }
            if devices.isEmpty && !fetchedAll {
                fetchedAll = true
                try await fetchKeys(serviceId, deviceId: nil)
                devices = try await database.pool.read { db in try self.activeDevices(db, serviceId: serviceId) }
            }
            if devices.isEmpty && isSelf { return SendResult(serviceId: serviceId, devices: [], sealed: false) }

            let cert = certificate
            let targets = devices
            let currentAccess = accessKey
            let encrypted: DirectAttempt? = try await database.pool.write { db in
                if let retry = payload.resendAuthorization {
                    try SendLog.authorize(db, retry, ourAci: self.account.aci, targets: targets)
                }
                do {
                    let capture = payload.plaintextContent == nil && !isSelf ? OutboundIdentities() : nil
                    let messages = try self.encrypt(db, padded, for: serviceId, devices: targets, certificate: cert, contentHint: payload.contentHint,
                                                    plaintextContent: payload.plaintextContent, groupId: payload.groupId, capture: capture)
                    // An empty device probe has no encrypted recipient.
                    let identity = messages.isEmpty && capture != nil
                        ? try ProtocolStore.identityRow(db, serviceId: serviceId)?.key : try capture?.checked(db, peer: serviceId)
                    return DirectAttempt(peer: serviceId, payload: payload, ids: messageIds, messages: messages,
                                         identity: identity, accessKey: currentAccess, story: storySend, scope: scope)
                } catch SignalError.untrustedIdentity {
                    // Upstream OutgoingMessage: close every session with them, fail the send.
                    try ProtocolStore.archiveSessions(db, serviceId: serviceId)
                    return nil
                }
            }
            guard let attempt = encrypted else { throw SendError.untrustedIdentities([serviceId]) }
            let destinations = attempt.devices
            do {
                try await attempt.submit(self)
                if logged {
                    let sealed = accessKey != nil || storySend
                    try await database.pool.write { db in
                        try payload.delivery?.accepted(db, account: self.account, payload: payload, ids: messageIds,
                                                       peers: [serviceId], proto: proto, sealed: sealed)
                        try SendLog.record(db, timestamp: payload.timestamp, contentHint: payload.contentHint.rawValue, proto: proto, urgent: payload.urgent,
                                           recipient: serviceId, devices: destinations, messageIds: messageIds, groupId: payload.groupId, story: payload.story)
                    }
                }
                return SendResult(serviceId: serviceId, devices: destinations, sealed: accessKey != nil || storySend)
            } catch let error as ChatRequestError {
                switch (error.status, error) {
                case (409, .http(_, _, let b)):
                    struct Mismatch: Decodable { var missingDevices: [UInt32]?; var extraDevices: [UInt32]? }
                    let m = try JSONDecoder().decode(Mismatch.self, from: b)
                    try await database.pool.write { db in try self.archive(db, serviceId: serviceId, devices: m.extraDevices ?? []) }
                    for d in m.missingDevices ?? [] { try await fetchKeys(serviceId, deviceId: d) }
                case (410, .http(_, _, let b)):
                    struct Stale: Decodable { var staleDevices: [UInt32]? }
                    let stale = try JSONDecoder().decode(Stale.self, from: b).staleDevices ?? []
                    try await database.pool.write { db in try self.archive(db, serviceId: serviceId, devices: stale) }
                    for d in stale { try await fetchKeys(serviceId, deviceId: d) }
                case (401, _) where accessKey != nil:
                    // Wrong or outdated access key: fall back to an authenticated (unsealed) send.
                    accessKey = nil
                    certificate = nil
                case (404, _):
                    throw SendError.unregistered(serviceId)
                default:
                    throw error
                }
            }
        }
        throw SendError.deviceMismatchUnresolved(serviceId)
    }

    // MARK: sessions

    /// Devices of `serviceId` with a usable session (never our own device).
    func activeDevices(_ db: Database, serviceId: String) throws -> [UInt32] {
        let rows = try Row.fetchAll(db, sql: "SELECT deviceId, record FROM sessions WHERE ourServiceId = ? AND serviceId = ? ORDER BY deviceId",
                                    arguments: [account.aci, serviceId])
        return try rows.compactMap { row in
            let device = UInt32(row["deviceId"] as Int)
            if serviceId == account.aci && device == account.deviceId { return nil }
            return try SessionRecord(bytes: row["record"] as Data).hasCurrentState ? device : nil
        }
    }

    func archive(_ db: Database, serviceId: String, devices: [UInt32]) throws {
        let ctx = DatabaseStoreContext(db)
        for d in devices {
            let address = try ProtocolAddress(name: serviceId, deviceId: d)
            guard let session = try store.loadSession(for: address, context: ctx) else { continue }
            session.archiveCurrentState()
            try store.storeSession(session, for: address, context: ctx)
        }
    }

    func encrypt(_ db: Database, _ padded: Data, for serviceId: String, devices: [UInt32], certificate: SenderCertificate?,
                 contentHint: ContentHint, plaintextContent: Data? = nil, groupId: Data = Data(),
                 capture: OutboundIdentities? = nil) throws -> [DeviceMessage] {
        let ctx = DatabaseStoreContext(db, outbound: capture)
        let store = self.store
        let local = try ProtocolAddress(name: account.aci, deviceId: account.deviceId)
        return try devices.map { device in
            let address = try ProtocolAddress(name: serviceId, deviceId: device)
            guard let session = try store.loadSession(for: address, context: ctx) else { throw ProtocolStoreError.missing("session \(address)") }
            let registrationId = try session.remoteRegistrationId()
            let message = try plaintextContent.map { try CiphertextMessage(PlaintextContent(bytes: $0)) }
                ?? signalEncrypt(message: padded, for: address, localAddress: local, sessionStore: store, identityStore: store, context: ctx)
            let type: Int
            let content: Data
            if let certificate {
                let usmc = try UnidentifiedSenderMessageContent(message, from: certificate, contentHint: contentHint, groupId: groupId)
                content = try sealedSenderEncrypt(usmc, for: address, identityStore: store, context: ctx)
                type = Signalservice_Envelope.TypeEnum.unidentifiedSender.rawValue
            } else {
                content = message.serialize()
                type = message.messageType == .preKey ? Signalservice_Envelope.TypeEnum.prekeyMessage.rawValue
                    : message.messageType == .plaintext ? Signalservice_Envelope.TypeEnum.plaintextContent.rawValue
                    : Signalservice_Envelope.TypeEnum.doubleRatchet.rawValue
            }
            return DeviceMessage(type: type, destinationDeviceId: device, destinationRegistrationId: registrationId, content: content.base64EncodedString())
        }
    }

    /// A single send attempt owns the wire request and its authorization.
    /// A retry builds a new attempt from the newly encrypted device list.
    struct DirectAttempt: Sendable {
        let peer: String
        let payload: OutgoingPayload
        let ids: [String]
        let messages: [DeviceMessage]
        let identity: Data?
        let accessKey: Data?
        let story: Bool
        let scope: (@Sendable () throws -> Void)?

        var devices: [UInt32] { messages.map(\.destinationDeviceId) }
        var path: String { "/v1/messages/\(peer)" + (story ? "?story=true" : "") }

        func body(local: String) throws -> Data {
            try JSONEncoder().encode(MessageList(messages: messages, timestamp: payload.timestamp,
                                                online: payload.online && peer != local, urgent: payload.urgent))
        }

        func authorization(_ sender: MessageSender) -> @Sendable () throws -> Void {
            let check = sender.authorization(to: peer, groupId: payload.groupId, messageIds: ids,
                retracting: payload.onlyRetracts, groupUpdate: payload.isGroupUpdateOnly, encryptedIdentity: identity,
                resend: payload.resendAuthorization, resendTargets: devices, profileKey: payload.attachedProfileKey,
                media: payload.media, delivery: payload.delivery)
            return { try check(); try scope?() }
        }

        struct Request: Sendable {
            let path: String
            let body: Data
            // nil selects the authenticated socket. An empty header set is a story.
            let anonymousHeaders: [String: String]?
            let authorize: @Sendable () throws -> Void
        }

        func request(_ sender: MessageSender) throws -> Request {
            let headers = story ? [:] : accessKey.map { ["unidentified-access-key": $0.base64EncodedString()] }
            return try Request(path: path, body: body(local: sender.account.aci),
                               anonymousHeaders: headers, authorize: authorization(sender))
        }

        func submit(_ sender: MessageSender) async throws {
            let wire = try request(sender)
            await sender.beforeSubmission?()
            if let headers = wire.anonymousHeaders {
                _ = try await sender.socket.unauthenticatedRequest("PUT", wire.path, json: wire.body, headers: headers, authorize: wire.authorize)
            } else {
                _ = try await sender.socket.authenticatedRequest("PUT", wire.path, json: wire.body, authorize: wire.authorize)
            }
        }
    }

    /// PUT v1/messages body (upstream OutgoingMessage.getMessageList / server IncomingMessageList).
    struct DeviceMessage: Encodable, Sendable {
        var type: Int
        var destinationDeviceId: UInt32
        var destinationRegistrationId: UInt32
        var content: String
    }
    struct MessageList: Encodable {
        var messages: [DeviceMessage]
        var timestamp: UInt64
        var online: Bool
        var urgent: Bool
    }

    // MARK: pre-key bundles

    struct KeysResponse: Decodable {
        struct Signed: Decodable { var keyId: UInt32; var publicKey: String; var signature: String }
        struct OneTime: Decodable { var keyId: UInt32; var publicKey: String }
        struct Device: Decodable {
            var deviceId: UInt32
            var registrationId: UInt32
            var signedPreKey: Signed
            var pqPreKey: Signed
            var preKey: OneTime?
        }
        var identityKey: String
        var devices: [Device]
    }

    /// Fetches pre-key bundles (one device, or all with `deviceId == nil`) and starts sessions.
    func fetchKeys(_ serviceId: String, deviceId: UInt32?) async throws {
        let body: Data
        do {
            body = try await socket.authenticatedRequest("GET", "/v2/keys/\(serviceId)/\(deviceId.map(String.init) ?? "*")")
        } catch let e as ChatRequestError where e.status == 404 {
            if deviceId != nil { return }   // device went away: the next attempt reports it as extra
            throw SendError.unregistered(serviceId)
        }
        let keys = try JSONDecoder().decode(KeysResponse.self, from: body)
        let trusted = try await database.pool.write { db in try self.process(db, keys, serviceId: serviceId) }
        if !trusted { throw SendError.untrustedIdentities([serviceId]) }
    }

    /// Starts a session per device from the pre-key bundles. Returns false, with no session
    /// started, when the identity key they come with is not trusted for sending. In that
    /// case the key is put on record the way upstream's follow-up profile fetch does
    /// (`updateIdentityKey`): a changed key raises the notice and waits for approval.
    func process(_ db: Database, _ keys: KeysResponse, serviceId: String) throws -> Bool {
        func bytes(_ s: String) throws -> Data {
            guard let d = Data(lenientBase64: s) else { throw SendError.invalidKeysResponse("base64") }
            return d
        }
        let ctx = DatabaseStoreContext(db)
        let store = self.store
        let identity = try IdentityKey(bytes: try bytes(keys.identityKey))
        let local = try ProtocolAddress(name: account.aci, deviceId: account.deviceId)
        for d in keys.devices {
            if serviceId == account.aci && d.deviceId == account.deviceId { continue }
            let bundle: PreKeyBundle
            if let pre = d.preKey {
                bundle = try PreKeyBundle(registrationId: d.registrationId, deviceId: d.deviceId, prekeyId: pre.keyId, prekey: try PublicKey(try bytes(pre.publicKey)),
                                          signedPrekeyId: d.signedPreKey.keyId, signedPrekey: try PublicKey(try bytes(d.signedPreKey.publicKey)),
                                          signedPrekeySignature: try bytes(d.signedPreKey.signature), identity: identity,
                                          kyberPrekeyId: d.pqPreKey.keyId, kyberPrekey: try KEMPublicKey(try bytes(d.pqPreKey.publicKey)),
                                          kyberPrekeySignature: try bytes(d.pqPreKey.signature))
            } else {
                bundle = try PreKeyBundle(registrationId: d.registrationId, deviceId: d.deviceId,
                                          signedPrekeyId: d.signedPreKey.keyId, signedPrekey: try PublicKey(try bytes(d.signedPreKey.publicKey)),
                                          signedPrekeySignature: try bytes(d.signedPreKey.signature), identity: identity,
                                          kyberPrekeyId: d.pqPreKey.keyId, kyberPrekey: try KEMPublicKey(try bytes(d.pqPreKey.publicKey)),
                                          kyberPrekeySignature: try bytes(d.pqPreKey.signature))
            }
            do {
                try processPreKeyBundle(bundle, for: try ProtocolAddress(name: serviceId, deviceId: d.deviceId), ourAddress: local,
                                        sessionStore: store, identityStore: store, context: ctx)
            } catch SignalError.untrustedIdentity {
                try store.updateIdentityKey(db, identity, serviceId: serviceId)
                return false
            }
        }
        return true
    }

    // MARK: helpers

    /// The unidentified-delivery access key to try for a recipient (upstream getSendOptions):
    /// none when they have sealed sender disabled; the all-zero key when they accept it from
    /// anyone; otherwise the key derived from their profile key, or, while we know neither
    /// their mode nor their profile key, the all-zero key, which the server accepts only for
    /// an unrestricted recipient (a 401 falls back to an authenticated send).
    static func accessKey(_ db: Database, serviceId: String) throws -> Data? {
        guard let json = try String.fetchOne(db, sql: "SELECT json FROM conversations WHERE serviceId = ? AND type = 'private'", arguments: [serviceId]) else {
            return nil
        }
        let c = try MessageStore.jsonObject(json)
        let mode = c["sealedSender"] as? Int ?? SealedSenderMode.unknown.rawValue
        if mode == SealedSenderMode.disabled.rawValue { return nil }
        if mode == SealedSenderMode.unrestricted.rawValue { return zeroAccessKey }
        guard let b64 = c["profileKey"] as? String, let key = Data(base64Encoded: b64), key.count == 32 else { return zeroAccessKey }
        return try ProfileKey(contents: key).deriveAccessKey()
    }

    /// The access key derived from the contact's profile key, when we have it (the only key
    /// that says anything about the contact; used for key-transparency lookups).
    static func derivedAccessKey(_ db: Database, serviceId: String) throws -> Data? {
        guard let json = try String.fetchOne(db, sql: "SELECT json FROM conversations WHERE serviceId = ? AND type = 'private'", arguments: [serviceId]),
              let b64 = try MessageStore.jsonObject(json)["profileKey"] as? String, let key = Data(base64Encoded: b64), key.count == 32 else { return nil }
        return try ProfileKey(contents: key).deriveAccessKey()
    }

    /// Upstream ZERO_ACCESS_KEY.
    static let zeroAccessKey = Data(count: 16)

    /// Desktop padMessage: plaintext ‖ 0x80 ‖ 0x00…, total length (n + 2) rounded up to a
    /// multiple of 80 (upstream PADDING_BLOCK), minus 1.
    static let paddingBlock = 80
    static func pad(_ plaintext: Data) -> Data {
        let withTerminator = plaintext.count + 2
        let paddedLength = ((withTerminator + paddingBlock - 1) / paddingBlock) * paddingBlock - 1
        var out = plaintext
        out.append(0x80)
        out.append(contentsOf: repeatElement(0, count: paddedLength - out.count))
        return out
    }
}

/// Upstream SEALED_SENDER (ts/types/SealedSender.std.ts).
public enum SealedSenderMode: Int, Sendable {
    case unknown = 0, enabled = 1, disabled = 2, unrestricted = 3
}

extension Data {
    /// Base64 with or without padding: the server's key adapters may omit it (upstream's
    /// Bytes.fromBase64 accepts both).
    init?(lenientBase64 s: String) {
        self.init(base64Encoded: s + String(repeating: "=", count: (4 - s.count % 4) % 4))
    }
}
