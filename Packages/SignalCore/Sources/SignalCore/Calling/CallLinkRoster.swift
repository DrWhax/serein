import Foundation
import GRDB
import LibSignalClient
import SignalRingRTC
import Synchronization

/// One room's independent client-side view of the SFU. The calling helper
/// supplies a claim, never the URL, authorization header or response body.
@MainActor final class CallLinkRoster {
    typealias Scope = @Sendable () throws -> Void

    /// Both observations can originate at the same SFU. A current Signal
    /// witness remains mandatory even when they agree.
    nonisolated static func profileGrant(confirmation: @escaping Scope, witness: @escaping Scope) -> Scope {
        {
            try confirmation()
            try witness()
        }
    }

    nonisolated static func profileScope(database: SignalDatabase, peer: String, identity: Data,
                                         membership: @escaping Scope) -> Scope {
        {
            try membership()
            try database.pool.read { db in
                try checkProfilePermission(db, peer: peer)
                guard identity.count == 33, try ProtocolStore.identityKeyBytes(db, serviceId: peer) == identity,
                      try !ProtocolStore.needsApproval(db, serviceId: peer) else { throw CallingError.noRecipient }
            }
        }
    }

    /// Only the authenticated Signal receive path supplies these facts.
    static func witness(_ envelope: CallMessageEnvelope, call: GroupCall, localDevice: UInt32,
                        database: SignalDatabase, now: Int64 = MessageStore.now()) -> Scope? {
        let m = envelope.message
        guard !envelope.destinationIsPni, envelope.senderDevice > 0,
              !m.hasDestinationDeviceID || m.destinationDeviceID == localDevice,
              !m.hasOffer, !m.hasAnswer, !m.hasBusy, !m.hasHangup, m.iceUpdate.isEmpty,
              m.hasOpaque, m.opaque.hasData, let identity = envelope.receivedIdentity,
              let stamp = Int64(exactly: envelope.serverTimestamp), stamp > 0, now >= stamp,
              now - stamp <= 120_000,
              let membership = call.corroborateLinkMember(CallingService.uuidBytes(envelope.sender), mediaKey: m.opaque.data)
        else { return nil }
        return profileScope(database: database, peer: envelope.sender, identity: identity, membership: membership)
    }

    nonisolated static func checkProfilePermission(_ db: Database, peer: String) throws {
        guard try MessageSender.mayShareProfile(db, peer: peer) else { throw CallingError.noRecipient }
    }
    struct Claim: Equatable, Sendable {
        let version: UUID
        let era: String
        let local: UInt32
        let devices: [UInt32: Data]

        @MainActor init?(_ call: GroupCall) {
            guard call.kind == .callLink, call.localDeviceState.joinState == .joined,
                  let era = call.peekInfo?.eraId, !era.isEmpty, era.utf8.count <= 256,
                  let local = call.localDeviceState.demuxId, local > 0, local & 15 == 0,
                  let remotes = call.remoteDeviceStates, (1...4096).contains(remotes.count) else { return nil }
            var devices: [UInt32: Data] = [:]
            for remote in remotes {
                guard remote.demuxId != local, remote.demuxId > 0, remote.demuxId & 15 == 0,
                      remote.userId.count == 16, devices.updateValue(remote.userId, forKey: remote.demuxId) == nil
                else { return nil }
            }
            self.version = call.linkRosterVersion
            self.era = era
            self.local = local
            self.devices = devices
        }
    }

    struct Snapshot: Sendable {
        private struct Response: Decodable {
            struct Device: Decodable { let demuxId: UInt32; let opaqueUserId: String? }
            let conferenceId: String
            let participants: [Device]
            let pendingClients: [Device]?
        }
        let era: String
        let devices: [UInt32: Data]

        init(_ body: Data, params: CallLinkSecretParams) throws {
            guard body.count <= 1 << 20 else { throw HTTPError.invalidResponse }
            let response = try JSONDecoder().decode(Response.self, from: body)
            let pending = response.pendingClients ?? []
            guard !response.conferenceId.isEmpty, response.conferenceId.utf8.count <= 256,
                  response.participants.count + pending.count <= 4096 else { throw HTTPError.invalidResponse }
            var devices: [UInt32: Data] = [:], seen = Set<UInt32>()
            for device in response.participants + pending {
                guard device.demuxId > 0, device.demuxId & 15 == 0, seen.insert(device.demuxId).inserted
                else { throw HTTPError.invalidResponse }
            }
            for device in response.participants {
                guard let opaque = device.opaqueUserId, let bytes = PeekInfo.ciphertext(opaque) else {
                    throw HTTPError.invalidResponse
                }
                let identity = try params.decrypt(UuidCiphertext(contents: bytes))
                devices[device.demuxId] = identity.serviceIdBinary
            }
            self.era = response.conferenceId
            self.devices = devices
        }

        func confirms(_ claim: Claim, local: Data, recipients: [Data]) -> Bool {
            guard era == claim.era, devices[claim.local] == local,
                  !recipients.isEmpty, recipients.count <= 4096 else { return false }
            let targets = Set(recipients)
            guard !targets.contains(local), targets.count == recipients.count else { return false }
            var matched = Set<Data>()
            for (demux, aci) in claim.devices where targets.contains(aci) {
                guard devices[demux] == aci else { return false }
                matched.insert(aci)
            }
            // A partial view of a target's devices cannot vouch for a
            // changed audience. Unrelated accounts do not affect a send.
            guard matched == targets else { return false }
            return devices.allSatisfy { !targets.contains($0.value) || claim.devices[$0.key] == $0.value }
        }
    }

    private let local: Data
    private let read: @Sendable () async throws -> Snapshot
    private var flight: (id: UUID, claim: Claim, task: Task<Snapshot?, Never>, started: ContinuousClock.Instant)?
    nonisolated private let current = Mutex<UUID?>(nil)
    private var pinnedEra: String?

    init(local: Data, read: @escaping @Sendable () async throws -> Snapshot) {
        self.local = local
        self.read = read
    }

    convenience init(http: HTTPClient, sfu: URL, root: CallLinkRootKey, presentation: Data, local: Data) throws {
        let url = sfu.appending(path: "v2/conference/participants")
        var headers = ["Authorization": "Bearer auth." + presentation.base64EncodedString(),
                       "X-Room-Id": try root.deriveRoomId().hexString]
        if let epoch = root.epoch { headers["X-Epoch"] = String(epoch) }
        self.init(local: local) { [headers] in
            var client = http
            client.maxResponseBytes = 1 << 20
            let response = try await client.send("GET", url, headers: headers)
            guard response.status == 200 else { throw HTTPError.invalidResponse }
            return try Snapshot(response.body, params: .deriveFromRootKey(root.bytes))
        }
    }

    func invalidate() {
        current.withLock { $0 = nil }
        flight?.task.cancel()
        flight = nil
    }

    /// Coalesce simultaneous key and profile requests. A changed roster
    /// invalidates an outstanding read. A new read retires any older grant.
    func confirm(_ call: GroupCall, recipients: [Data], now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) async -> Scope? {
        guard let claim = Claim(call), pinnedEra == nil || pinnedEra == claim.era else {
            invalidate()
            return nil
        }
        let start = now()
        if flight?.claim != claim || flight.map({ start >= $0.started + .seconds(2) }) == true {
            invalidate()
            let id = UUID()
            current.withLock { $0 = id }
            flight = (id, claim, Task { [read] in try? await read() }, start)
        }
        guard let attempt = flight, let snapshot = await attempt.task.value,
              !Task.isCancelled, flight?.id == attempt.id, Claim(call) == claim,
              snapshot.confirms(claim, local: local, recipients: recipients) else { return nil }
        pinnedEra = snapshot.era
        let deadline = attempt.started + .seconds(15)
        guard now() < deadline else { return nil }
        let id = attempt.id
        return { [weak self] in
            guard let self, !Task.isCancelled, now() < deadline, self.current.withLock({ $0 == id }) else {
                throw CallingError.noRecipient
            }
        }
    }
}
