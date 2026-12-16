// Calling (Phase 6): CallMessage ↔ ringrtc CallingMessage, call-history syncs through the
// receive pipeline, and call links, ICE relays and group membership proofs against the
// mock server (which also plays the SFU's call-link API).

import Foundation
import GRDB
import LibSignalClient
import SignalProtos
import RingRTCNative
@testable import SignalRingRTC
import Testing
import CryptoKit
@testable import SignalCore

@Suite(.serialized) struct CallingTests {
    #if SEREIN_CALL_TEST_PEER
    @Test func localCallLinkTestPeerAdmissionAndSFUScope() throws {
        #expect(try LocalCallLinkTestPeer.passkey(nil, restrictions: .none) == nil)
        #expect(throws: LocalCallLinkTestPeerError.approvalRequired) { try LocalCallLinkTestPeer.passkey(nil, restrictions: .adminApproval) }
        #expect(throws: LocalCallLinkTestPeerError.approvalRequired) { try LocalCallLinkTestPeer.passkey(nil, restrictions: .unknown) }
        let admin = Data(repeating: 7, count: 32)
        #expect(try LocalCallLinkTestPeer.passkey(admin, restrictions: .adminApproval) == admin)
        let aci = Data(repeating: 0x15, count: 16)
        var peek = PeekInfo()
        #expect(LocalCallLinkTestPeer.ownDevices(peek, aci: aci) == [])
        peek.devices = [.init(demuxId: 16, userId: aci)]
        peek.deviceCountIncludingPendingDevices = 1
        peek.deviceCountExcludingPendingDevices = 1
        #expect(LocalCallLinkTestPeer.ownDevices(peek, aci: aci) == [16])
        peek.devices[0].userId = nil
        #expect(LocalCallLinkTestPeer.ownDevices(peek, aci: aci) == nil)
        peek.devices[0].userId = aci
        peek.deviceCountIncludingPendingDevices = 2
        #expect(LocalCallLinkTestPeer.ownDevices(peek, aci: aci) == nil)
        peek.devices.append(.init(demuxId: 32, userId: aci))
        peek.deviceCountExcludingPendingDevices = 2
        #expect(LocalCallLinkTestPeer.ownDevices(peek, aci: aci) == [16, 32])
        peek.devices[1].userId = Data(repeating: 2, count: 16)
        #expect(LocalCallLinkTestPeer.ownDevices(peek, aci: aci) == nil)
        peek.devices[1].userId = aci
        peek.devices[1].demuxId = 16
        #expect(LocalCallLinkTestPeer.ownDevices(peek, aci: aci) == nil)
        peek.devices[1].demuxId = 0
        #expect(LocalCallLinkTestPeer.ownDevices(peek, aci: aci) == nil)

        let scope = ["Authorization": "Bearer auth.fixture", "X-Room-Id": "room", "X-Epoch": "91"]
        let joinHeaders = scope.merging(["Content-Type": "application/json"]) { $1 }
        let body = Data("{}".utf8)
        #expect(LocalCallLinkTestPeer.permitsRequest(.get, scope, nil, expected: scope))
        #expect(LocalCallLinkTestPeer.permitsRequest(.put, joinHeaders, body, expected: scope))
        #expect(!LocalCallLinkTestPeer.permitsRequest(.delete, scope, nil, expected: scope))
        #expect(!LocalCallLinkTestPeer.permitsRequest(.get, scope, body, expected: scope))
        #expect(!LocalCallLinkTestPeer.permitsRequest(.put, joinHeaders, nil, expected: scope))
        #expect(!LocalCallLinkTestPeer.permitsRequest(.put, joinHeaders.merging(["X-Room-Id": "elsewhere"]) { $1 }, body, expected: scope))
        #expect(!LocalCallLinkTestPeer.permitsRequest(.put, joinHeaders.merging(["Cookie": "extra"]) { $1 }, body, expected: scope))
    }
    #endif

    @MainActor @Test func callingMessageProtoRoundTrip() {
        let m = CallingMessage(offer: OfferMessage(callId: 0xFFFF_0000_1234, type: .videoCall, opaque: Data([1, 2, 3])),
                               iceCandidates: [IceCandidateMessage(callId: 7, opaque: Data([9])), IceCandidateMessage(callId: 7, opaque: Data([8]))],
                               hangup: HangupMessage(callId: 7, type: .needPermission, deviceId: 3), opaque: OpaqueMessage(data: Data([4])),
                               destinationDeviceId: 2)
        let p = CallingService.proto(m, urgency: .handleImmediately)
        #expect(p.offer.id == 0xFFFF_0000_1234 && p.offer.type == .offerVideoCall && p.offer.opaque == Data([1, 2, 3]))
        #expect(p.iceUpdate.count == 2 && p.hangup.type == .hangupNeedPermission && p.hangup.deviceID == 3)
        #expect(p.opaque.urgency == .handleImmediately && p.opaque.data == Data([4]) && p.destinationDeviceID == 2)
        #expect(CallingService.callingMessage(p) == m)

        // Fields without a call id or opaque bytes are dropped, as upstream does.
        var bad = Signalservice_CallMessage()
        bad.offer.id = 5
        bad.iceUpdate = [Signalservice_CallMessage.IceUpdate()]
        bad.busy.id = 0
        let parsed = CallingService.callingMessage(bad)
        #expect(parsed.offer == nil && parsed.iceCandidates == nil && parsed.busy == nil)
    }

    @Test func iceServerListFromRelays() throws {
        let json = #"{"relays":[{"urls":["turn:a.example"],"urlsWithIps":["turn:1.2.3.4"],"hostname":"a.example","username":"u","password":"p","ttl":86400}]}"#
        let r = try JSONDecoder().decode(CallingService.RelaysResponse.self, from: Data(json.utf8))
        let servers = CallingService.iceServers(r)
        #expect(servers == [IceServer(username: "u", password: "p", hostname: "a.example", urls: ["turn:1.2.3.4"]),
                            IceServer(username: "u", password: "p", hostname: "", urls: ["turn:a.example"])])
    }

    /// Optional resources: verified by size and SHA-512, cached on disk, refetched when the
    /// cached copy no longer matches, rejected when the download does not match.
    @Test func optionalResourceVerification() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("signalsafe-optional-\(UUID())")
        let src = FileManager.default.temporaryDirectory.appendingPathComponent("signalsafe-remote-\(UUID()).bin")
        defer { try? FileManager.default.removeItem(at: dir); try? FileManager.default.removeItem(at: src) }
        let payload = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try payload.write(to: src)
        let digest = Data(SHA512Digest(payload)).base64EncodedString()
        let good = OptionalResource(name: "x.bin", url: src, size: payload.count, digest: digest)
        let store = OptionalResources(directory: dir)
        #expect(try await store.data(for: good) == payload)
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("x.bin").path))
        // A corrupted cache is ignored and replaced by a fresh, verified copy.
        try Data([1, 2, 3]).write(to: dir.appendingPathComponent("x.bin"))
        #expect(try await OptionalResources(directory: dir).data(for: good) == payload)
        let bad = OptionalResource(name: "y.bin", url: src, size: payload.count, digest: Data(repeating: 0, count: 64).base64EncodedString())
        await #expect(throws: OptionalResourceError.invalidRemoteResource("y.bin")) { try await store.data(for: bad) }
        #expect(!OptionalResource(name: "z", url: src, size: payload.count + 1, digest: digest).matches(payload))
        #expect(OptionalResource.callingDredWeights.size == 1_998_208)
    }

    /// CallEvent and CallLogEvent syncs from the phone update call history; a CallLinkUpdate
    /// records the link and queues its refresh.
    @Test func callSyncsFromPhone() async throws {
        try await LinkedClient.with { c in
            let callId: UInt64 = 0x1234_5678_9ABC
            let alice = c.aliceAci
            let now = UInt64(Date().timeIntervalSince1970 * 1000)
            _ = try await c.server.call("phoneSync", ["timestamp": now, "callEvent": [
                "conversationId": UUID(uuidString: alice)!.data.base64EncodedString(), "callId": String(callId), "timestamp": now - 5000,
                "type": "AUDIO_CALL", "direction": "INCOMING", "event": "ACCEPTED"] as [String: any Sendable]])
            try await c.eventually("call history row") { db in
                try String.fetchOne(db, sql: "SELECT status FROM callsHistory WHERE callId = ?", arguments: [String(callId)]) == "Accepted"
            }
            try await c.eventually("call-history message") { db in
                try Int.fetchOne(db, sql: "SELECT count(*) FROM messages WHERE type = 'call-history' AND callId = ?", arguments: [String(callId)]) == 1
            }

            _ = try await c.server.call("phoneSync", ["timestamp": now + 1, "callLogEvent": ["type": "CLEAR", "timestamp": now] as [String: any Sendable]])
            try await c.eventually("history cleared") { db in
                try String.fetchOne(db, sql: "SELECT status FROM callsHistory WHERE callId = ?", arguments: [String(callId)]) == "Deleted"
                    && (try Int.fetchOne(db, sql: "SELECT count(*) FROM messages WHERE type = 'call-history'") ?? -1) == 0
            }

            let rootKey = Data((0..<16).map { UInt8($0) })
            let admin = Data(repeating: 7, count: 32)
            _ = try await c.server.call("phoneSync", ["timestamp": now + 2, "callLinkUpdate": [
                "rootKey": rootKey.base64EncodedString(), "adminPasskey": admin.base64EncodedString()] as [String: any Sendable]])
            let roomId = try CallLinkStore.roomId(rootKey: rootKey)
            try await c.eventually("call link recorded") { db in
                try CallLinkStore.get(db, roomId: roomId)?.adminKey == admin
                    && (try Int.fetchOne(db, sql: "SELECT count(*) FROM callsHistory WHERE peerId = ? AND mode = 'Adhoc'", arguments: [roomId]) ?? 0) == 1
            }
        }
    }

    /// Creating, reading, renaming and deleting a call link through ringrtc → our HTTP →
    /// the mock SFU, with the zkgroup credentials from the chat server.
    @Test func callLinksAgainstMockServer() async throws {
        try await LinkedClient.with { c in
            let http = HTTPClient(rootCertificatesDER: c.endpoints.rootCertificatesDER)
            let groupsAPI = GroupsAPI(http: http, endpoints: c.endpoints, credentials: c.groupCredentials)
            let sfu = try #require(c.endpoints.sfuURL)
            let calling = try await MainActor.run {
                try CallingService(account: c.account, database: c.database, socket: c.socket, http: http, messenger: c.messenger, groups: groupsAPI,
                                   credentials: c.groupCredentials, config: CallingConfig(sfuURL: sfu), endpoint: NativeEndpoint.factory)
            }

            // The editor can open as soon as the link and its sync job are committed.
            await c.jobs.stopAndWait()
            let link = try await calling.createCallLink()
            #expect(link.adminKey?.isEmpty == false && !link.revoked && link.roomId.count == 64)
            let stored = try await c.database.pool.read { db in try CallLinkStore.get(db, roomId: link.roomId) }
            #expect(stored?.adminKey == link.adminKey)
            let pending = try await c.database.pool.read { db in
                try Int.fetchOne(db, sql: "SELECT count(*) FROM jobs WHERE queueType = ?", arguments: [CallLinkUpdateSyncJob.queueType])
            }
            #expect(pending == 1)
            await c.jobs.start()
            let sync = try await c.server.json("waitForSyncMessage", ["kind": "callLinkUpdate"])
            #expect((sync["callLinkUpdate"] as? [String: Any])?["rootKey"] as? String == link.rootKey.base64EncodedString())

            let rootKey = try CallLinkRootKey.fromBytes(link.rootKey)
            let read = try await calling.readCallLink(rootKey: rootKey)
            #expect(read != nil && read?.revoked == false)

            let renamed = try await calling.updateCallLinkName(link, name: "Book club")
            #expect(renamed.name == "Book club")
            let name = try await c.database.pool.read { db in try CallLinkStore.get(db, roomId: link.roomId)?.name }
            #expect(name == "Book club")

            // The refresh job (a link learned from a sync or storage) re-reads the SFU state.
            try await c.database.pool.write { db in try db.execute(sql: "DELETE FROM callLinks WHERE roomId = ?", arguments: [link.roomId]) }
            try await calling.refreshCallLink(CallLinkRefreshJob(rootKey: link.rootKey.base64EncodedString(), adminKey: link.adminKey?.base64EncodedString(),
                                                                 source: "test"))
            let refreshed = try await c.database.pool.read { db in try CallLinkStore.get(db, roomId: link.roomId) }
            #expect(refreshed?.name == "Book club" && refreshed?.adminKey == link.adminKey)

            try await calling.deleteCallLink(link)
            let deleted = try await c.database.pool.read { db in try CallLinkStore.get(db, roomId: link.roomId) }
            #expect(deleted?.deleted == true && deleted?.deletedAt != nil)
            #expect(try await calling.readCallLink(rootKey: rootKey) == nil)
        }
    }

    @Test func relaysAndMembershipProof() async throws {
        try await LinkedClient.with { c in
            let http = HTTPClient(rootCertificatesDER: c.endpoints.rootCertificatesDER)
            let groupsAPI = GroupsAPI(http: http, endpoints: c.endpoints, credentials: c.groupCredentials)
            let calling = try await MainActor.run {
                try CallingService(account: c.account, database: c.database, socket: c.socket, http: http, messenger: c.messenger, groups: groupsAPI,
                                   credentials: c.groupCredentials, config: CallingConfig(sfuURL: URL(string: "https://localhost:\(c.server.ready.port)/callingService")!),
                                   endpoint: NativeEndpoint.factory)
            }
            let servers = await calling.iceServers()
            #expect(servers.count >= 2 && servers.allSatisfy { !$0.urls.isEmpty || $0.hostname == "" })

            let g = try await c.server.json("createGroup", ["title": "Calls"])
            let keys = try GroupKeys(masterKey: Data(base64Encoded: g["masterKey"] as! String)!)
            let proof = try await groupsAPI.membershipProof(keys)
            #expect(!proof.isEmpty && String(data: proof, encoding: .utf8) != nil)
        }
    }
}

private func SHA512Digest(_ d: Data) -> [UInt8] { Array(SHA512.hash(data: d))
}

/// The Calls tab groups consecutive calls with the same peer, type, direction and status within
/// four hours; deleted calls are left out.
@Suite struct CallHistoryGroupTests {
    @Sendable static func call(_ id: String, _ peer: String, _ t: Int64, _ status: CallStatus, _ dir: CallDirection = .incoming) -> CallHistoryDetails {
        CallHistoryDetails(details: CallDetails(callId: id, peerId: peer, ringerId: nil, startedById: nil, mode: .direct, type: .audio,
                                                direction: dir, timestamp: t), status: status)
    }

    @Test func callIdsStayWithTheirOriginalPeer() async throws {
        try await LinkedClient.with { c in
            try await c.database.pool.write { db in
                let original = Self.call("42", "a", 100, .missed)
                try CallHistoryStore.save(db, original)
                let collision = Self.call("42", "b", 200, .accepted)
                #expect(try !CallHistoryStore.save(db, collision))
                #expect(try CallHistoryStore.get(db, callId: "42") == original)
                let applied = try CallHistoryStore.applyGroupCallUpdate(db, conversationId: "other", peerId: "group",
                                                                        callId: "42", canCreate: true, timestamp: 300)
                #expect(!applied)
                #expect(try CallHistoryStore.get(db, callId: "42") == original)
            }
        }
    }

    @Test func groupSyncKeepsKnownRingerAndCreator() throws {
        var details = CallDetails(callId: "1", peerId: "a", ringerId: "b", startedById: "c",
                                  mode: .group, type: .group, direction: .incoming, timestamp: 100)
        let previous = CallHistoryDetails(details: details, status: .genericGroupCall)
        details.ringerId = nil
        details.startedById = nil
        let event = CallEventDetails(details: details, event: .local(.accepted), eventSource: "sync", eventTimestamp: 200)
        let next = try CallHistoryTransitions.transition(previous, event)
        #expect(next.details.ringerId == "b" && next.details.startedById == "c")
    }

    @Test func callHistoryGroups() async throws {
        try await LinkedClient.with { c in
            let h: Int64 = 3_600_000
            try await c.database.pool.write { db in
                for x in [Self.call("1", "a", 10 * h, .missed), Self.call("2", "a", 9 * h, .missed), Self.call("3", "a", 3 * h, .missed),
                          Self.call("4", "b", 2 * h, .accepted, .outgoing), Self.call("5", "a", 1 * h, .deleted)] {
                    try CallHistoryStore.save(db, x)
                }
            }
            let groups = try await c.database.pool.read { try CallHistoryStore.groups($0) }
            #expect(groups.map { $0.calls.map(\.callId) } == [["1", "2"], ["3"], ["4"]])
            #expect(groups[0].status == .missed && groups[0].timestamp == 10 * h && groups[2].direction == .outgoing)
        }
    }

    // MARK: hanging up during setup

    @MainActor static func makeCalling(_ c: LinkedClient) throws -> CallingService {
        let http = HTTPClient(rootCertificatesDER: c.endpoints.rootCertificatesDER)
        let sfu = URL(string: "https://localhost:\(c.server.ready.port)/callingService")!
        return try CallingService(account: c.account, database: c.database, socket: c.socket, http: http, messenger: c.messenger,
                                  groups: GroupsAPI(http: http, endpoints: c.endpoints, credentials: c.groupCredentials),
                                  credentials: c.groupCredentials, config: CallingConfig(sfuURL: sfu), endpoint: NativeEndpoint.factory)
    }

    /// Polls `condition` for up to five seconds.
    @MainActor static func eventually(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else { Issue.record("timed out: \(what)"); return }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    @Test func groupObserverLivesUntilTheEndpointEndsItsCall() async throws {
        try await LinkedClient.with { c in try await Self.checkObserverLifetime(c) }
    }

    @MainActor private static func checkObserverLifetime(_ c: LinkedClient) async throws {
        let service = try makeCalling(c)
        let room = "solo"
        func attach() throws -> GroupCall {
            let observer = GroupObserver(service: service, conversationId: room, mode: .adhoc, keys: nil)
            let call = try #require(service.rtc.getGroupCall(groupId: Data(repeating: 1, count: 32), sfuUrl: service.config.sfuURL.absoluteString,
                                                             hkdfExtraInfo: Data(), audioLevelsIntervalMillis: nil, dredDuration: nil,
                                                             svcConfig: nil, observer: observer))
            service.callsLookup[room] = .group(call)
            service.observers[room] = observer
            return call
        }
        var joined = false
        var ended: [CallEndReason] = []
        service.onEvent = { [weak service] event in
            if case .groupCallChanged(room, _) = event { joined = service?.groupCall(for: room)?.localDeviceState.joinState == .joined }
            if case .groupCallEnded(room, let reason) = event { ended.append(reason) }
        }
        var camera: [Bool] = []
        service.onCameraNeeded = { camera.append($0) }
        let call = try attach()
        // joinCallLinkCall applies these settings before the first asynchronous connection event.
        call.setOutgoingAudioMuted(true)
        call.setOutgoingVideoMuted(true)
        #expect(service.groupCall(for: room) === call)
        #expect(camera.allSatisfy { !$0 })
        call.handleConnectionStateChanged(.connecting)
        call.handleJoinStateChanged(.joined, demuxId: 16)
        #expect(joined)
        call.setOutgoingVideoMuted(false)
        #expect(camera.last == true)
        let oldObserver = try #require(service.observers[room])
        call.handleConnectionStateChanged(.notConnected)
        // As upstream: a client that is not connected stops the camera at once, before its
        // end arrives, and still owns the room until then.
        #expect(camera.last == false)
        #expect(service.groupCall(for: room) === call)
        call.handleEnded(.iceFailedAfterConnected, CallSummary(.null))
        #expect(ended == [.iceFailedAfterConnected])
        #expect(service.groupCall(for: room) == nil && service.observers[room] == nil)

        let retry = try attach()
        oldObserver.onLocalDeviceStateChanged(call)
        oldObserver.onEnded(call, reason: .internalFailure, summary: CallSummary(.null))
        #expect(service.groupCall(for: room) === retry)
        #expect(ended == [.iceFailedAfterConnected])
        // The Swift backend can send handleEnded directly, with no final connection event.
        retry.handleEnded(.deviceExplicitlyDisconnected, CallSummary(.null))
        #expect(service.groupCall(for: room) == nil)
        #expect(ended == [.iceFailedAfterConnected, .deviceExplicitlyDisconnected])

        let key = try CallLinkRootKey.fromBytes(Data(1...16))
        let previous = try await service.connectCallLinkCall(roomId: room, rootKey: key, adminPasskey: nil)
        service.endCall(conversationId: room)
        #expect(service.groupCall(for: room) == nil)
        let next = try await service.connectCallLinkCall(roomId: room, rootKey: key, adminPasskey: nil)
        #expect(next !== previous)
        #expect(service.groupCall(for: room) === next)
        service.endCall(conversationId: room)
    }

    /// A hang-up at each of a direct call's setup suspensions (the recipient lookup, the
    /// profile-sharing write): setup gives up, the call is never announced, and none is left.
    @Test func hangupDuringDirectCallSetup() async throws {
        try await LinkedClient.with { c in
            let alice = c.aliceAci
            let t = TestClock.next()
            try await c.server.call("sendText", ["from": "alice", "text": "call me", "timestamp": t])
            _ = try await c.log.waitFor("alice's message") { if case .message(_, _, _, _, t, _, _, _) = $0 { true } else { false } }
            let id = try #require(try await c.database.pool.read { db in
                try String.fetchOne(db, sql: "SELECT id FROM conversations WHERE type = 'private' AND serviceId = ?", arguments: [alice])
            })
            try await Self.directSetupHangups(c, id)
        }
    }

    @MainActor static func directSetupHangups(_ c: LinkedClient, _ id: String) async throws {
        try await makeCalling(c).withSteps(["direct.recipient", "direct.profileSharing"]) { calling, events in
            await #expect(throws: CallingError.cancelled) {
                try await calling.startOutgoingDirectCall(conversationId: id, hasLocalAudio: true, hasLocalVideo: true)
            }
            try await eventually("no call left") { calling.callsLookup.isEmpty && (calling.rtc.call?.state ?? .ended) == .ended }
            #expect(!events.announcedACall && !calling.isPresenting)
        }
    }

    /// The same for a group call (looking up the group, then joining the connected call): the
    /// call is never joined, and a joined-callback still pending for it would not warm up the
    /// microphone.
    @Test func hangupDuringGroupCallSetup() async throws {
        try await LinkedClient.with { c in
            let g = try await c.server.json("createGroup", ["title": "Calls", "members": ["alice", "phone"]])
            let groupId = try #require(g["id"] as? String)
            _ = try await c.server.json("sendGroupText", ["groupId": groupId, "text": "hi", "timestamp": TestClock.next()])
            _ = try await c.log.waitFor("group update") { if case .other("groupUpdated", _) = $0 { return true } else { return false } }
            let id = try #require(try await c.database.pool.read { db in try String.fetchOne(db, sql: "SELECT id FROM conversations WHERE type = 'group'") })
            try await Self.groupSetupHangups(c, id)
        }
    }

    @MainActor static func groupSetupHangups(_ c: LinkedClient, _ id: String) async throws {
        var sawConnectedCall = false
        try await makeCalling(c).withSteps(["group.info", "group.join"]) { calling, events in
            let generation = calling.setupGeneration
            var connected: GroupCall?
            let checkpoint = calling.setupCheckpoint
            calling.setupCheckpoint = { step in
                connected = connected ?? calling.groupCall(for: id)
                await checkpoint?(step)
            }
            await #expect(throws: CallingError.cancelled) {
                try await calling.joinGroupCall(conversationId: id, hasLocalAudio: true, hasLocalVideo: false, shouldRing: false)
            }
            #expect((calling.groupCall(for: id)?.localDeviceState.joinState ?? .notJoined) == .notJoined)
            if let connected {
                sawConnectedCall = true
                let observer = GroupObserver(service: calling, conversationId: id, mode: .group, keys: nil)
                #expect(!observer.isCurrent(connected, generation: generation))
            }
            try await eventually("no call left") { calling.callsLookup.isEmpty }
            #expect(!events.announcedACall)
        }
        #expect(sawConnectedCall)   // the second step really had a call to cancel
    }
}

/// The events a CallingService emitted.
@MainActor final class CallEvents {
    var all: [CallingEvent] = []
    var announcedACall: Bool {
        all.contains { if case .outgoingCall = $0 { true } else if case .joinedAdhocCall = $0 { true } else { false } }
    }
}

extension CallingService {
    /// Runs `body` once per step, with a hang-up at that step's checkpoint.
    @MainActor func withSteps(_ steps: [String], _ body: @MainActor (CallingService, CallEvents) async throws -> Void) async throws {
        for step in steps {
            let events = CallEvents()
            onEvent = { events.all.append($0) }
            setupCheckpoint = { [unowned self] s in if s == step { self.hangup() } }
            try await body(self, events)
            setupCheckpoint = nil
        }
    }
}
