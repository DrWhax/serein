// Changing groups (ts/groups.preload.ts modifyGroupV2 / createGroupV2 and the operations the
// UI calls): build against the freshest state, PATCH, retry on 409, apply the signed change the
// server returns, and send it to everyone it concerns (a group update DataMessage), with a
// transcript to our other devices.

import Foundation
import GRDB
import LibSignalClient
import SignalProtos

public typealias CredentialProvider = @Sendable (String) async throws -> ExpiringProfileKeyCredential?

extension GroupsService {
    /// `MAX_EMBEDDED_GROUP_CHANGE_BYTES` (ts/textsecure/SendMessage.preload.ts)
    static let maxEmbeddedGroupChangeBytes = 2048

    public static let maxModifyAttempts = 5

    static func modificationBase(stored: GroupV2State?, known: GroupV2State?) -> GroupV2State? {
        guard let known, known.revision > (stored?.revision ?? -1) else { return stored }
        return known
    }

    /// Desktop modifyGroupV2 gives conflicts one minute and invalidates
    /// profile credentials at most once across all five attempts. Keep local
    /// application and delivery outside the loop after a successful PATCH.
    static func modifyAttempts<T: Sendable>(
        isolation: isolated (any Actor)? = #isolation,
        start: Int64, now: () -> Int64,
        patch: () async throws -> T?,
        refresh: () async throws -> Void,
        renew: () async throws -> Void,
        expired: () -> Void
    ) async throws -> T? {
        var renewed = false
        for _ in 0..<maxModifyAttempts {
            try Task.checkCancellation()
            do {
                return try await patch()
            } catch let error as HTTPError {
                guard case .status(let status, _) = error else { throw error }
                if status == 409 {
                    guard now() <= start + 60_000 else {
                        expired()
                        throw error
                    }
                    try await refresh()
                } else if status == 400 && !renewed {
                    try await renew()
                    renewed = true
                } else {
                    throw error
                }
            }
        }
        // Desktop exits the bounded loop without applying or announcing a change.
        return nil
    }

    static func invalidateCredentials(_ db: Database, peers: [String], owner: String) throws {
        for peer in Set(peers) {
            if peer == owner {
                try Items.remove(db, "profileKeyCredential")
            } else if let id = try String.fetchOne(db, sql: "SELECT id FROM conversations WHERE serviceId = ? AND type = 'private'", arguments: [peer]) {
                try MessageStore.updateConversationJSON(db, conversationId: id) {
                    $0["profileKeyCredential"] = nil
                    $0["profileKeyCredentialExpiration"] = nil
                }
            }
        }
    }

    /// Wires the member-credential source (ProfileService.expiringCredential) and the sender.
    public func configure(credentials: @escaping CredentialProvider, sender: GroupSender) {
        credentialProvider = credentials
        groupSender = sender
    }

    var serverPublicParams: Data { api.credentials.serverParamsData }

    func builder(_ keys: GroupKeys, _ state: GroupV2State) throws -> GroupActionBuilder {
        try GroupActionBuilder(keys: keys, state: state, ourAci: ourAci, serverPublicParams: serverPublicParams)
    }

    /// `modifyGroupV2`
    @discardableResult
    public func modify(_ keys: GroupKeys, inviteLinkPassword: Data? = nil, knownState: GroupV2State? = nil, syncOnly: Bool = false,
                       deleteData: GroupDeleteData? = nil, usingCredentialsFrom peers: [String] = [],
                       build: @escaping @Sendable (GroupActionBuilder) async throws -> GroupActions?) async throws -> [String] {
        try await serialized(keys.groupIdBase64) {
            try await self.modifyNow(keys, inviteLinkPassword: inviteLinkPassword, knownState: knownState, syncOnly: syncOnly, deleteData: deleteData,
                                     peers: peers, build: build)
        }
    }

    func modifyNow(_ keys: GroupKeys, inviteLinkPassword: Data?, knownState: GroupV2State?, syncOnly: Bool = false,
                   deleteData: GroupDeleteData? = nil, peers: [String],
                   build: @escaping @Sendable (GroupActionBuilder) async throws -> GroupActions?) async throws -> [String] {
        let start = MessageStore.now()
        if knownState == nil {
            _ = try? await updateNow(keys, newRevision: nil, groupChange: nil, timestamp: nil)
        }
        let change = try await Self.modifyAttempts(start: start, now: { MessageStore.now() }, patch: {
            () async throws -> (Signalservice_GroupChangeResponse, GroupV2State, GroupStore.Stored)? in
            let stored = try await database.pool.write { try GroupStore.conversation($0, keys: keys) }
            guard let state = Self.modificationBase(stored: stored.state, known: knownState) else {
                throw GroupsServiceError.notFound
            }
            guard let actions = try await build(try builder(keys, state)) else { return nil }
            guard GroupChangeApply.follows(state.revision, Int(actions.version)) else {
                throw GroupsServiceError.badChange("revision mismatch")
            }
            let response = try await api.modify(actions, keys: keys, inviteLinkPassword: inviteLinkPassword)
            return (response, state, stored)
        }, refresh: {
            _ = try await updateNow(keys, newRevision: nil, groupChange: nil, timestamp: nil)
        }, renew: {
            let owner = ourAci
            try await database.pool.write { db in
                try Self.invalidateCredentials(db, peers: peers, owner: owner)
            }
        }, expired: {
            Task { [weak self] in _ = try? await self?.update(keys) }
        })
        guard let (response, state, stored) = change else { return [] }
        return try await applyOwnChange(response, keys: keys, before: state, stored: stored,
                                        syncOnly: syncOnly, deleteData: deleteData)
    }

    /// Applies the signed change from our own PATCH, then announces it.
    func applyOwnChange(_ response: Signalservice_GroupChangeResponse, keys: GroupKeys, before: GroupV2State, stored: GroupStore.Stored,
                        syncOnly: Bool = false, deleteData: GroupDeleteData? = nil) async throws -> [String] {
        let signed = response.groupChange
        let actions = try GroupCipher(keys).decryptActions(try GroupActions(serializedBytes: signed.actions))
        let timestamp = UInt64(MessageStore.now())
        var withSource = actions
        withSource.sourceServiceId = withSource.sourceServiceId ?? ourAci
        let ids = try await integrate([(withSource, nil)], stored: stored,
                                      timestamp: timestamp, endorsements: response.groupSendEndorsementsResponse.isEmpty ? nil : response.groupSendEndorsementsResponse,
                                      deleteData: deleteData, preview: before)
        let after = try await database.pool.read { try GroupStore.load($0, conversationId: stored.conversationId)?.state } ?? before
        try await sendUpdate(keys, revision: after.revision, groupChange: try signed.serializedData(), before: before, after: after, timestamp: timestamp,
                             syncOnly: syncOnly, deleteData: deleteData)
        return ids
    }

    /// The group update DataMessage (`sendGroupUpdate`): to members before and after, invited
    /// ACIs and requesters affected, and a transcript to our devices (`syncOnly`: only that).
    func sendUpdate(_ keys: GroupKeys, revision: Int, groupChange: Data?, before: GroupV2State?, after: GroupV2State, timestamp: UInt64,
                    syncOnly: Bool = false, deleteData: GroupDeleteData? = nil) async throws {
        guard let groupSender else { return }
        var context = Signalservice_GroupContextV2()
        context.masterKey = keys.masterKey
        context.revision = UInt32(revision)
        // MAX_EMBEDDED_GROUP_CHANGE_BYTES: a larger change is not embedded; members fetch it
        // from the group server.
        if let groupChange, groupChange.count <= Self.maxEmbeddedGroupChangeBytes { context.groupChange = groupChange }
        if let deleteData { context.deleteData = deleteData.proto }
        var data = Signalservice_DataMessage()
        data.groupV2 = context
        data.timestamp = timestamp
        var recipients = Set(after.membersV2.map(\.aci) + (before?.membersV2.map(\.aci) ?? []))
        recipients.formUnion(after.pendingMembersV2.map(\.serviceId).filter { !$0.hasPrefix("PNI:") })
        recipients.formUnion((before?.pendingAdminApprovalV2 ?? []).map(\.aci))
        recipients.remove(ourAci)
        let sharing = try await database.pool.read { db in
            try Bool.fetchOne(db, sql: "SELECT json ->> '$.profileSharing' FROM conversations WHERE groupId = ?", arguments: [keys.groupIdBase64]) ?? false
        }
        if sharing, Self.areAllInGroup(recipients, after), let pk = account.profileKey { data.profileKey = pk }
        var content = Signalservice_Content()
        content.dataMessage = data
        if !syncOnly {
            _ = try await groupSender.send(OutgoingPayload(content: content, timestamp: timestamp, contentHint: .resendable), keys: keys,
                                           recipients: Array(recipients))
        }
        var sent = Signalservice_SyncMessage.Sent()
        sent.timestamp = timestamp
        sent.message = data
        var sync = Messenger.syncMessage()
        sync.sent = sent
        var syncContent = Signalservice_Content()
        syncContent.syncMessage = sync
        _ = try? await groupSender.sender.send(OutgoingPayload(content: syncContent, timestamp: timestamp), to: ourAci)
    }

    /// `areAllInGroup`: removed members, revoked invitees and denied requesters still get the
    /// update, but then it does not carry our profile key.
    static func areAllInGroup(_ recipients: Set<String>, _ state: GroupV2State) -> Bool {
        recipients.isSubset(of: state.membersV2.map(\.aci) + state.pendingMembersV2.map(\.serviceId))
    }

    func credential(_ aci: String) async throws -> ExpiringProfileKeyCredential? {
        guard let credentialProvider else { return nil }
        return try await credentialProvider(aci)
    }

    // MARK: create

    /// `createGroupV2`: returns the new group's keys.
    public func create(title: String, description: String? = nil, avatar: Data? = nil, expireTimer: Int? = nil, members: [String]) async throws -> GroupKeys {
        let keys = try GroupKeys.generate()
        guard let ours = try await credential(ourAci) else { throw GroupsServiceError.badChange("no profile key credential for us") }
        let creator = try builder(keys, GroupV2State()).presentation(ours)
        var others: [(String, Data?)] = []
        for aci in members where aci != ourAci {
            let c = try? await credential(aci)
            others.append((aci, try c.map { try builder(keys, GroupV2State()).presentation($0) }))
        }
        var uploadedKey: String? = nil
        if let avatar {
            var blob = Signalservice_GroupAttributeBlob()
            blob.avatar = avatar
            uploadedKey = try await api.uploadAvatar(try GroupCipher(keys).encryptAttribute(blob), keys: keys)
        }
        let avatarKey = uploadedKey
        let proto = try GroupActionBuilder.newGroup(keys: keys, title: title, description: description, avatarKey: avatarKey, expireTimer: expireTimer,
                                                    creator: creator, members: others, ourAci: ourAci, now: MessageStore.now())
        let response = try await api.create(proto, keys: keys)
        let (state, profileKeys) = try GroupCipher(keys).decryptState(response.hasGroup ? response.group : proto)
        let ourAci = self.ourAci, ourPni = self.ourPni, timestamp = UInt64(MessageStore.now())
        let conversationId = try await database.pool.write { db -> String in
            let stored = try GroupStore.conversation(db, keys: keys)
            try GroupStore.save(db, conversationId: stored.conversationId, state: state, ourAci: ourAci)
            try MessageStore.updateConversationJSON(db, conversationId: stored.conversationId) { $0["profileSharing"] = true }
            try GroupStore.saveProfileKeys(db, profileKeys, ourAci: ourAci)
            let messages = GroupDiff.extract(old: nil, current: state, ourAci: ourAci, ourPni: ourPni, source: ourAci)
            try GroupStore.appendChangeMessages(db, conversationId: stored.conversationId, messages, timestamp: timestamp)
            return stored.conversationId
        }
        if !response.groupSendEndorsementsResponse.isEmpty {
            try await saveEndorsements(response.groupSendEndorsementsResponse, keys: keys, state: state)
        }
        if let avatar, let store {
            let saved = try store.storeLocally(avatar)
            try await database.pool.write { db in
                try MessageStore.updateConversationJSON(db, conversationId: conversationId) { json in
                    json["avatar"] = ["url": avatarKey ?? "", "path": saved.path, "localKey": saved.localKey.base64EncodedString(), "hash": saved.plaintextHash]
                }
            }
        }
        try await sendUpdate(keys, revision: 0, groupChange: nil, before: nil, after: state, timestamp: timestamp)
        try await recordVerifiedName(keys, title)
        return keys
    }

    /// `groupVerifiedNameHash`: a name we gave the group ourselves is verified, so its hero shows
    /// no "group name not verified" warning. A name someone else sets is not (until a sync says so).
    func recordVerifiedName(_ keys: GroupKeys, _ title: String) async throws {
        try await database.pool.write { db in
            let stored = try GroupStore.conversation(db, keys: keys)
            try MessageStore.updateConversationJSON(db, conversationId: stored.conversationId) {
                $0["groupVerifiedNameHash"] = GroupNames.verifiedHash(title)
            }
            try StorageWriteBack.conversationChanged(db, conversationId: stored.conversationId)
        }
    }

    // MARK: operations

    public func addMembers(_ keys: GroupKeys, _ acis: [String]) async throws {
        try await modify(keys, usingCredentialsFrom: acis) { b in
            var credentials: [(String, ExpiringProfileKeyCredential?)] = []
            for aci in acis { credentials.append((aci, try? await self.credential(aci))) }
            return try b.addMembers(credentials, now: MessageStore.now())
        }
    }

    /// `removeFromGroupV2`; with `deleteData` the member's devices delete the group's messages.
    public func removeMember(_ keys: GroupKeys, _ aci: String, deleteData: Bool = false) async throws {
        try await modify(keys, deleteData: deleteData ? GroupDeleteData(sender: ourAci, memberAcis: [aci]) : nil) { try $0.deleteMember(aci) }
    }

    /// Leaving: as an admin with other members, upstream requires promoting someone first.
    public func leave(_ keys: GroupKeys) async throws {
        let ourAci = self.ourAci
        // Taking back a request to join: our saved member list may be stale, so only our own
        // devices hear of it from us.
        let state = try await database.pool.read { db in
            try String.fetchOne(db, sql: "SELECT id FROM conversations WHERE groupId = ?", arguments: [keys.groupIdBase64])
                .flatMap { try GroupStore.load(db, conversationId: $0)?.state }
        }
        let requesting = state.map { !$0.isMember(ourAci) && $0.isPendingApproval(ourAci) } ?? false
        try await modify(keys, syncOnly: requesting) { b in
            if b.state.isMember(ourAci) { return try b.deleteMember(ourAci) }
            if b.state.isPending(ourAci) { return try b.deletePending([ourAci]) }
            if b.state.isPendingApproval(ourAci) { return try b.denyRequest(ourAci) }
            return nil
        }
    }

    public func setTitle(_ keys: GroupKeys, _ title: String) async throws {
        try await modify(keys) { try $0.updateAttributes(title: title) }
        try await recordVerifiedName(keys, title)
    }
    public func setDescription(_ keys: GroupKeys, _ text: String) async throws { try await modify(keys) { try $0.updateAttributes(description: text) } }

    public func setAvatar(_ keys: GroupKeys, _ image: Data?) async throws {
        var key: String? = nil
        if let image {
            var blob = Signalservice_GroupAttributeBlob()
            blob.avatar = image
            key = try await api.uploadAvatar(try GroupCipher(keys).encryptAttribute(blob), keys: keys)
        }
        let avatarKey = key
        try await modify(keys) { try $0.updateAttributes(avatarKey: .some(avatarKey)) }
    }

    public func setDisappearingMessagesTimer(_ keys: GroupKeys, seconds: Int) async throws { try await modify(keys) { try $0.disappearingMessagesTimer(seconds) } }
    public func setAnnouncementsOnly(_ keys: GroupKeys, _ on: Bool) async throws { try await modify(keys) { $0.announcementsOnly(on) } }
    public func setAttributesAccess(_ keys: GroupKeys, _ access: Int) async throws { try await modify(keys) { $0.attributesAccess(access) } }
    public func setMembersAccess(_ keys: GroupKeys, _ access: Int) async throws { try await modify(keys) { $0.membersAccess(access) } }
    public func setMemberLabelAccess(_ keys: GroupKeys, _ access: Int) async throws { try await modify(keys) { $0.memberLabelAccess(access) } }
    public func setRole(_ keys: GroupKeys, _ aci: String, role: Int) async throws { try await modify(keys) { try $0.modifyRole(aci, role: role) } }
    public func setMemberLabel(_ keys: GroupKeys, _ aci: String, emoji: String?, label: String?) async throws {
        try await modify(keys) { try $0.modifyLabel(aci, emoji: emoji, label: label) }
    }
    public func approveRequest(_ keys: GroupKeys, _ aci: String) async throws { try await modify(keys) { try $0.approveRequest(aci) } }
    public func denyRequest(_ keys: GroupKeys, _ aci: String) async throws { try await modify(keys) { try $0.denyRequest(aci) } }
    public func revokeInvites(_ keys: GroupKeys, _ serviceIds: [String]) async throws { try await modify(keys) { try $0.deletePending(serviceIds) } }
    public func ban(_ keys: GroupKeys, _ serviceId: String) async throws { try await modify(keys) { try $0.ban(serviceId) } }
    public func unban(_ keys: GroupKeys, _ serviceId: String) async throws { try await modify(keys) { try $0.unban(serviceId) } }
    /// `terminateGroup`; with `deleteData` every member's devices delete the group's messages, ours
    /// too, and the server forgets who was in it.
    public func terminate(_ keys: GroupKeys, deleteData: Bool = false) async throws {
        try await modify(keys, deleteData: deleteData ? GroupDeleteData(sender: ourAci, terminate: true) : nil) { $0.terminate(clearMembership: deleteData) }
    }

    /// Turns the link on (ANY, or ADMINISTRATOR when joins need approval), keeping its password.
    public func setInviteLink(_ keys: GroupKeys, access: Int) async throws {
        try await modify(keys) { b in
            if b.state.groupInviteLinkPassword == nil {
                return b.newGroupLink(password: GroupActionBuilder.newInviteLinkPassword(), access: access)
            }
            return b.addFromInviteLinkAccess(access)
        }
    }

    public func resetInviteLink(_ keys: GroupKeys) async throws { try await modify(keys) { $0.inviteLinkPassword(GroupActionBuilder.newInviteLinkPassword()) } }
    public func disableInviteLink(_ keys: GroupKeys) async throws { try await modify(keys) { $0.addFromInviteLinkAccess(GroupAccess.unsatisfiable) } }

    /// Accept an invite to our ACI or PNI (`buildPromoteMemberChange`).
    public func acceptInvite(_ keys: GroupKeys) async throws {
        let ourAci = self.ourAci, ourPni = self.ourPni
        try await modify(keys, usingCredentialsFrom: [ourAci]) { b in
            guard let ours = try await self.credential(ourAci) else { throw GroupsServiceError.badChange("no profile key credential for us") }
            if b.state.isPending(ourAci) { return try b.acceptInvite(ours, invitedPni: nil) }
            if let ourPni, b.state.isPending(ourPni) { return try b.acceptInvite(ours, invitedPni: ourPni) }
            return nil
        }
    }

    /// Our new profile key for every group we are in (`buildModifyMemberProfileKeyChange`).
    public func shareProfileKey(_ keys: GroupKeys) async throws {
        try await modify(keys, usingCredentialsFrom: [ourAci]) { b in
            guard let ours = try await self.credential(b.ourAci) else { return nil }
            return try b.modifyOurProfileKey(ours)
        }
    }
}

/// `computeGroupNameHash`: base64(SHA-256(name)).
public enum GroupNames {
    public static func verifiedHash(_ name: String) -> String { SignalCrypto.sha256(Data(name.utf8)).base64EncodedString() }

    /// `isGroupNameVerified`: the hash recorded for the group matches its current name.
    public static func isVerified(name: String?, hash: String?) -> Bool {
        guard let name, !name.isEmpty, let hash else { return false }
        return verifiedHash(name) == hash
    }
}
