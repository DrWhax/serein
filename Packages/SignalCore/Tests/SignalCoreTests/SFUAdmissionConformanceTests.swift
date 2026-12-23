// Verification/CallBoundary/CallBoundary/Admission.lean. Run the same
// schedules through RingRTC's event handlers and SignalCore's real cache.
// The in-process endpoint has no sockets, audio or video.
import Foundation
import GRDB
import LibSignalClient
import SignalProtos
import Synchronization
import Testing
@testable import SignalCore
@testable import SignalRingRTC

private enum AdmissionOracle {
    static var path: String {
        ProcessInfo.processInfo.environment["SEREIN_CALLBOUNDARY_ORACLE"] ??
            URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("../../../../Verification/CallBoundary/.lake/build/bin/oracle").standardized.path
    }
    static var available: Bool { FileManager.default.isExecutableFile(atPath: path) }

    static func schedules(_ mode: String = "admission") throws -> [String] {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = [mode]
        process.standardOutput = output
        try process.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return String(decoding: bytes, as: UTF8.self).split(separator: "\n").map(String.init)
    }
}

private final class AdmissionEndpoint: RingRTCEndpoint {
    let generation: UInt64 = 0
    func command(_ name: String, _ fields: [String: JSONValue], generation: UInt64?) throws -> JSONValue { .null }
    func waitEvents(timeoutMs: UInt32) -> EndpointEvents {
        Thread.sleep(forTimeInterval: Double(timeoutMs) / 1000)
        return .events([])
    }
    func sendVideoFrame(width: Int, height: Int, format: VideoPixelFormat, data: [UInt8], generation: UInt64?) -> Bool { false }
    func receiveVideoFrame(demuxId: UInt32, maxWidth: Int, maxHeight: Int, into buffer: inout [UInt8],
                           generation: UInt64?) -> (width: Int, height: Int)? { nil }
    func close() {}
}

@MainActor private final class AdmissionObserver: GroupCallObserver {
    func requestMembershipProof(_ groupCall: GroupCall) {}
    func requestGroupMembers(_ groupCall: GroupCall) {}
    func onLocalDeviceStateChanged(_ groupCall: GroupCall) {}
    func onRemoteDeviceStatesChanged(_ groupCall: GroupCall) {}
    func onAudioLevels(_ groupCall: GroupCall) {}
    func onLowBandwidthForVideo(_ groupCall: GroupCall, recovered: Bool) {}
    func onReactions(_ groupCall: GroupCall, reactions: [SignalRingRTC.Reaction]) {}
    func onRaisedHands(_ groupCall: GroupCall, raisedHands: [UInt32]) {}
    func onPeekChanged(_ groupCall: GroupCall) {}
    func onEnded(_ groupCall: GroupCall, reason: CallEndReason, summary: CallSummary) {}
    func onSpeechEvent(_ groupCall: GroupCall, event: SpeechEvent) {}
    func onRemoteMute(_ groupCall: GroupCall, demuxId: UInt32) {}
    func onObservedRemoteMute(_ groupCall: GroupCall, sourceDemuxId: UInt32, targetDemuxId: UInt32) {}
}

@Suite(.enabled(if: SystemOracle.available, "build the oracle: Tools/verify-system.sh"))
struct CallEvidenceInterleavingTests {
    @MainActor @Test func reconnectScopes() async throws {
        try await SFUAdmissionConformanceTests().compareReconnects()
    }

    @MainActor @Test func independentCallEvidence() async throws {
        try await SFUAdmissionConformanceTests().compareCallEvidence()
    }
}

@Suite(.enabled(if: AdmissionOracle.available, "build the oracle: Tools/verify-callboundary.sh"))
struct SFUAdmissionConformanceTests {
    private enum Failure: Error { case unknownEvent }
    private static let probes = [[1,2], [1], [2], [3], [2,1], [1,1], [], [0], [1,2]]

    private static func mediaKey(room: Data, demux: UInt8) -> Data {
        // The ordinary RingRTC DeviceToDevice media-key wire shape.
        Data([10, 74, 10, 32]) + room + Data([18, 38, 8, 0, 18, 32]) + Data(repeating: 71, count: 32) + Data([24, demux])
    }

    private static func participant(_ index: Int, _ demux: Int) -> [String: Any] {
        let ciphertext = CallLinkEndorsementTests().ciphertexts[index]
        return ["demuxId": demux, "opaqueUserId": ciphertext.hexString]
    }

    private static func response(_ mask: Int) throws -> CallLinkRoster.Snapshot {
        let local = participant(mask & 2 == 0 ? 0 : 2, 16)
        let guest = participant(mask & 8 == 0 ? 1 : 2, mask & 4 == 0 ? 32 : 48)
        let fields: [String: Any] = [
            "conferenceId": mask & 1 == 0 ? "current" : "other",
            "participants": mask & 32 != 0 ? [local, guest, participant(1, 64)] : (mask & 16 == 0 ? [local, guest] : [local]),
            "pendingClients": mask & 16 == 0 ? [] : [guest]
        ]
        let body = try JSONSerialization.data(withJSONObject: fields)
        return try CallLinkRoster.Snapshot(body, params: .deriveFromRootKey(Data(repeating: 0x42, count: 16)))
    }

    @MainActor private func room(_ rtc: RingRTC, _ observer: any GroupCallObserver) -> GroupCall {
        let call = GroupCall(kind: .callLink, endpoint: rtc.endpoint, observer: observer, clientId: 7)
        call.linkRoomId = Data(repeating: 42, count: 32)
        rtc.groupCallByClientId[7] = call
        call.handleConnectionStateChanged(.connected)
        call.handleJoinStateChanged(.joined, demuxId: 16)
        var peek = PeekInfo()
        peek.eraId = "current"
        call.handlePeekChanged(peek)
        call.handleRemoteDevicesChanged([device(32)])
        return call
    }

    private func device(_ demux: Int64) -> RemoteDeviceState {
        RemoteDeviceState(.object(["userId": .bytes(Data(repeating: 2, count: 16)), "demuxId": .int(demux)]))
    }

    @MainActor @Test func joinedDeviceConfirmation() throws {
        let answers = try AdmissionOracle.schedules("confirmation")
        try #require(answers.count == 64)
        let rtc = try RingRTC(endpoint: { _ in AdmissionEndpoint() })
        let observer = AdmissionObserver()
        let local = Data(repeating: 1, count: 16), guest = Data(repeating: 2, count: 16)
        let params = CallLinkSecretParams.deriveFromRootKey(Data(repeating: 0x42, count: 16))
        let call = room(rtc, observer)
        for mask in answers.indices {
            call.handleRemoteDevicesChanged(mask & 1 == 0 ? [device(32)] : [device(32),device(48)])
            let claim = try #require(CallLinkRoster.Claim(call))
            var joined = [Self.participant(0,16)]
            if mask & 2 != 0 { joined.append(Self.participant(1,32)) }
            if mask & 4 != 0 { joined.append(Self.participant(1,48)) }
            if mask & 8 != 0 { joined.append(Self.participant(2,64)) }
            let pending = mask & 2 == 0 && mask & 16 != 0 ? [Self.participant(1,32)] : []
            let fields: [String: Any] = ["conferenceId": mask & 32 == 0 ? "current" : "next",
                                        "participants": joined, "pendingClients": pending]
            let snapshot = try CallLinkRoster.Snapshot(JSONSerialization.data(withJSONObject: fields), params: params)
            let result = snapshot.confirms(claim, local: local, recipients: [guest])
            try #require(String(result) == answers[mask], "joined device set \(mask)")
        }
    }

    @MainActor @Test func rosterAgreement() async throws {
        let cases = try AdmissionOracle.schedules("roster")
        try #require(cases.count == 1024)
        let rtc = try RingRTC(endpoint: { _ in AdmissionEndpoint() })
        let observer = AdmissionObserver()
        let local = Data(repeating: 1, count: 16), guest = Data(repeating: 2, count: 16)
        let peer = try #require(CallingService.uuidString(guest))
        let snapshots = try (0..<32).map(Self.response)
        let (database, url) = try LinkedClient.temporaryDatabase()
        defer {
            try? database.pool.close()
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        }
        var shared = 0, authorized = 0
        let base = ContinuousClock.now
        for i in cases.indices {
            if i.isMultiple(of: 256) {
                try await database.pool.write { db in
                    let id = try MessageStore.privateConversation(db, serviceId: peer)
                    try MessageStore.updateConversationJSON(db, conversationId: id) { $0["profileSharing"] = i & 256 != 0 }
                    var blocked: [(id: String, blockedAt: Int64?)] = []
                    if i & 512 != 0 { blocked.append((peer, Int64(1))) }
                    try BlockedList.serviceIds.save(db, blocked)
                }
            }
            let call = room(rtc, observer)
            let captured = try #require(call.callLinkAuthorization(for: [guest]))
            let snapshot = snapshots[i % 32]
            let verifier = CallLinkRoster(local: local) { snapshot }
            let time = Mutex(base)
            let proof = await verifier.confirm(call, recipients: [guest], now: { time.withLock { $0 } })
            if i & 32 != 0 { verifier.invalidate() }
            time.withLock { $0 = base + .seconds(i & 64 == 0 ? 14 : 15) }
            if i & 128 != 0 {
                call.handleRemoteDevicesChanged([])
                call.handleRemoteDevicesChanged([device(32)])
            }
            var live = false, profile = false
            if let proof, (try? proof()) != nil, (try? captured()) != nil {
                live = true
                authorized += 1
                profile = try await database.pool.read { db in
                    (try? CallLinkRoster.checkProfilePermission(db, peer: peer)) != nil
                }
                if profile { shared += 1 }
            }
            let actual = "\(proof != nil) \(live) \(profile)"
            try #require(actual == cases[i], "roster mask \(i): Swift \(actual), Lean \(cases[i])")
        }
        #expect(authorized == 4 && shared == 1)
    }

    @MainActor fileprivate func compareCallEvidence() async throws {
        let rtc = try RingRTC(endpoint: { _ in AdmissionEndpoint() })
        let observer = AdmissionObserver()
        let guest = Data(repeating: 2, count: 16), local = Data(repeating: 1, count: 16)
        let peer = try #require(CallingService.uuidString(guest))
        let (db, url) = try LinkedClient.temporaryDatabase()
        defer { try? FileManager.default.removeItem(at: url) }
        let identity = IdentityKeyPair.generate().identityKey.serialize()
        let chat = try await db.pool.write { db in
            try ProtocolStore.setIdentity(db, serviceId: peer, key: identity, verified: .verified)
            return try MessageStore.privateConversation(db, serviceId: peer)
        }
        var cases: [String] = [], observed: [String] = []
        for i in 0..<64 {
            let b = (0..<6).map { (i >> $0) & 1 }
            let call = room(rtc, observer)
            if b[0] == 0 { call.handleRemoteDevicesChanged([device(48)]) }
            let snapshot = try Self.response(b[1] == 1 ? 0 : 16)
            let verifier = CallLinkRoster(local: local) { snapshot }
            let base = ContinuousClock.now, clock = Mutex(ContinuousClock.now)
            clock.withLock { $0 = base }
            var m = Signalservice_CallMessage()
            m.destinationDeviceID = 2
            m.opaque.data = Self.mediaKey(room: Data(repeating: 42, count: 32), demux: 32)
            let envelope = CallMessageEnvelope(receivedIdentity: b[2] == 1 ? identity : nil, sender: peer,
                senderDevice: 1, destinationIsPni: false, timestamp: 1, serverTimestamp: 999_999,
                receivedAt: 1_000_000, serverGuid: "evidence", message: m)
            let witness = CallLinkRoster.witness(envelope, call: call, localDevice: 2, database: db, now: 1_000_000)
            let confirmation = await verifier.confirm(call, recipients: [guest], now: { clock.withLock { $0 } })
            try await db.pool.write { db in
                try MessageStore.updateConversationJSON(db, conversationId: chat) { $0["profileSharing"] = b[5] == 1 }
            }
            if b[3] == 0 { call.handleRemoteDevicesChanged([]); call.handleRemoteDevicesChanged([device(32)]) }
            clock.withLock { $0 = base + .seconds(b[4] == 1 ? 14 : 15) }
            var allowed = false
            if let confirmation, let witness {
                let grant = CallLinkRoster.profileGrant(confirmation: confirmation, witness: witness)
                allowed = (try? grant()) != nil
            }
            cases.append("call " + b.map(String.init).joined(separator: " "))
            observed.append(allowed ? "1" : "0")
        }
        let expected = try SystemOracle.replay(cases, mode: "interleaving")
        #expect(observed == expected)
        #expect(observed.filter { $0 == "1" }.count == 1)
    }

    @MainActor @Test func authenticatedParticipation() async throws {
        let expected = try AdmissionOracle.schedules("evidence")
        try #require(expected.count == 256)
        let rtc = try RingRTC(endpoint: { _ in AdmissionEndpoint() })
        let observer = AdmissionObserver()
        let guest = Data(repeating: 2, count: 16)
        let peer = try #require(CallingService.uuidString(guest))
        let (database, url) = try LinkedClient.temporaryDatabase()
        defer {
            try? database.pool.close()
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        }
        let identity = IdentityKeyPair.generate().identityKey
        let other = IdentityKeyPair.generate().identityKey
        let address = try ProtocolAddress(name: peer, deviceId: 1)
        let store = ProtocolStore(ourServiceId: UUID().uuidString.lowercased(), identity: .generate(), registrationId: 1)
        try await database.pool.write { db in
            let chat = try MessageStore.privateConversation(db, serviceId: peer)
            try MessageStore.setProfileSharing(db, conversationId: chat)
            _ = try store.saveIdentity(identity, for: address, context: DatabaseStoreContext(db))
        }
        for i in expected.indices {
            let call = room(rtc, observer)
            let roomID = Data(repeating: i & 8 == 0 ? 42 : 43, count: 32)
            var message = Signalservice_CallMessage()
            message.destinationDeviceID = i & 2 == 0 ? 2 : 3
            message.opaque.data = Self.mediaKey(room: roomID, demux: i & 16 == 0 ? 32 : 48)
            if i & 32 != 0 { message.opaque.data.append(0) }
            let recorded = i & 64 == 0 ? identity : other
            let envelope = CallMessageEnvelope(receivedIdentity: i & 1 == 0 ? recorded.serialize() : nil,
                sender: peer, senderDevice: 1, destinationIsPni: false, timestamp: 1,
                serverTimestamp: i & 4 == 0 ? 880_000 : 879_999, receivedAt: 1_000_000, serverGuid: "fixture", message: message)
            let witness = CallLinkRoster.witness(envelope, call: call, localDevice: 2, database: database, now: 1_000_000)
            if i & 128 != 0 {
                call.handleRemoteDevicesChanged([])
                call.handleRemoteDevicesChanged([device(32)])
            }
            let valid = witness.map { (try? $0()) != nil } ?? false
            if i & 1 != 0 { call.handleJoinStateChanged(.pending, demuxId: nil) }
            var outgoing = Self.mediaKey(room: roomID, demux: i & 16 == 0 ? 16 : 32)
            if i & 32 != 0 { outgoing.append(0) }
            let permitted = call.isLocalCallLinkMediaKey(outgoing)
            try #require("\(valid) \(permitted)" == expected[i], "evidence mask \(i)")
        }
    }

    @MainActor @Test func conflictingSnapshots() async throws {
        let rtc = try RingRTC(endpoint: { _ in AdmissionEndpoint() })
        let observer = AdmissionObserver()
        let call = room(rtc, observer)
        let local = Data(repeating: 1, count: 16), guest = Data(repeating: 2, count: 16)
        let delayed = AsyncTestGate()
        let good = try Self.response(0), conflict = try Self.response(32)
        let counter = Mutex(0)
        let verifier = CallLinkRoster(local: local) {
            let n = counter.withLock { n in n += 1; return n }
            if n == 1 { await delayed.hold() }
            return n == 2 ? conflict : good
        }
        let base = ContinuousClock.now
        let first = Task { await verifier.confirm(call, recipients: [guest], now: { base }) }
        do { try await delayed.waitUntilEntered() }
        catch { await delayed.release(); throw error }
        let newer = await verifier.confirm(call, recipients: [guest], now: { base + .seconds(2) })
        await delayed.release()
        let late = await first.value
        #expect(newer == nil && late == nil)
        #expect(await verifier.confirm(call, recipients: [guest], now: { base + .seconds(3) }) == nil)
        let recovered = await verifier.confirm(call, recipients: [guest], now: { base + .seconds(4) })
        let scope = try #require(recovered)
        try scope()
        #expect(counter.withLock { $0 } == 3)
        var peek = PeekInfo()
        peek.eraId = "changed"
        call.handlePeekChanged(peek)
        #expect(await verifier.confirm(call, recipients: [guest]) == nil)
        #expect(throws: CallingError.noRecipient) { try scope() }
    }

    @MainActor fileprivate func compareReconnects() async throws {
        let expected = try SystemOracle.replay((0..<32).map { "6 \($0)" }, mode: "dispatch")
        let rtc = try RingRTC(endpoint: { _ in AdmissionEndpoint() })
        let observer = AdmissionObserver()
        let local = Data(repeating: 1, count: 16), guest = Data(repeating: 2, count: 16)
        let snapshot = try Self.response(0)
        for n in 0..<32 {
            let call = room(rtc, observer)
            let base = ContinuousClock.now
            let clock = Mutex(base)
            let verifier = CallLinkRoster(local: local) { snapshot }
            let membership = try #require(call.callLinkAuthorization(for: [guest]))
            let issued = await verifier.confirm(call, recipients: [guest], now: { clock.withLock { $0 } })
            let confirmation = try #require(issued)
            let held = CallLinkRoster.profileGrant(confirmation: confirmation, witness: membership)
            try held()
            let version = call.linkRosterVersion
            switch n % 8 {
            case 0: break
            case 1: call.handleRemoteDevicesChanged([])
            case 2: call.handleRemoteDevicesChanged([device(48)])
            case 3:
                call.handleConnectionStateChanged(.notConnected)
                call.handleConnectionStateChanged(.connected)
            case 4:
                call.handleJoinStateChanged(.notJoined, demuxId: nil)
                call.handleJoinStateChanged(.joined, demuxId: 16)
            case 5:
                call.handleJoinStateChanged(.joined, demuxId: 64)
                call.handleJoinStateChanged(.joined, demuxId: 16)
            case 6:
                var peek = PeekInfo()
                peek.eraId = "next"
                call.handlePeekChanged(peek)
                peek.eraId = "current"
                call.handlePeekChanged(peek)
            default:
                call.handleRemoteDevicesChanged([device(32), device(48)])
            }
            call.handleRemoteDevicesChanged([device(32)])
            #expect((version == call.linkRosterVersion) == (n % 8 == 0))
            if n & 8 != 0 { verifier.invalidate() }
            clock.withLock { $0 = base + .seconds(n & 16 == 0 ? 14 : 15) }
            let allowed = (try? held()) != nil
            #expect(String(allowed) == expected[n], "reconnect \(n)")
            let next = await verifier.confirm(call, recipients: [guest], now: { clock.withLock { $0 } })
            let fresh = try #require(next)
            try fresh()
            let renewedMembership = try #require(call.callLinkAuthorization(for: [guest]))
            try renewedMembership()
            #expect(throws: (any Error).self) { try held() }
        }
    }

    @MainActor @Test func rosterRetirement() async throws {
        let rtc = try RingRTC(endpoint: { _ in AdmissionEndpoint() })
        let observer = AdmissionObserver()
        let call = room(rtc, observer)
        let local = Data(repeating: 1, count: 16), guest = Data(repeating: 2, count: 16)
        try rtc.setSelfUuid(local)
        var unscoped = 0
        rtc.handleSendCallMessage = { _, _, _ in unscoped += 1 }
        rtc.handle(.object(["type": .string("sendCallMessage"), "recipientUuid": .bytes(guest), "message": .bytes(Data([1]))]))
        #expect(unscoped == 0)
        let gate = AsyncTestGate()
        let snapshot = try Self.response(0)
        let roster = CallLinkRoster(local: local) { await gate.hold(); return snapshot }
        let delayed = Task { await roster.confirm(call, recipients: [guest]) }
        do { try await gate.waitUntilEntered() }
        catch { await gate.release(); throw error }
        call.handleRemoteDevicesChanged([])
        call.handleRemoteDevicesChanged([device(32)])
        await gate.release()
        let result = await delayed.value
        #expect(result == nil)
        let current = await roster.confirm(call, recipients: [guest])
        try #require(current != nil)
        let scope = try #require(call.callLinkAuthorization(for: [guest]))
        call.handleRemoteDevicesChanged([device(48)])
        #expect(throws: RingRTCError.self) { try scope() }
        #expect(await roster.confirm(call, recipients: [guest]) == nil)
        call.handleRemoteDevicesChanged([device(32)])
        let again = try #require(call.callLinkAuthorization(for: [guest]))
        call.handleJoinStateChanged(.pending, demuxId: nil)
        #expect(throws: RingRTCError.self) { try again() }
        #expect(call.callLinkAuthorization(for: [guest]) == nil)
    }

    @MainActor @Test func independentRosterHTTPS() async throws {
        struct Site: Decodable { let port: Int }
        let server = try await MockServerHarness.start()
        do {
            let root = try CallLinkRootKey.fromBytes(Data(repeating: 0x42, count: 16))
            let site = try await server.decode(Site.self, "callLinkRosterSite", [
                "roomId": try root.deriveRoomId().hexString, "members": CallLinkEndorsementTests().ciphertexts.map(\.hexString)
            ])
            let local = Data(repeating: 1, count: 16), joined = Data(repeating: 2, count: 16)
            let pending = Data(repeating: 3, count: 16)
            let rtc = try RingRTC(endpoint: { _ in AdmissionEndpoint() })
            let observer = AdmissionObserver()
            let call = room(rtc, observer)
            call.linkRoomId = try root.deriveRoomId()
            call.handleRemoteDevicesChanged([device(32), RemoteDeviceState(.object(["userId": .bytes(pending), "demuxId": .int(48)]))])
            let http = HTTPClient(rootCertificatesDER: [server.ready.certificateAuthorityDER])
            func verifier(_ path: String, _ token: Data) throws -> CallLinkRoster {
                guard let url = URL(string: "https://localhost:\(site.port)/\(path)") else { throw HTTPError.invalidResponse }
                return try CallLinkRoster(http: http, sfu: url, root: root, presentation: token, local: local)
            }
            let valid = try verifier("roster", Data([1,2,3]))
            let accepted = await valid.confirm(call, recipients: [joined])
            let scope = try #require(accepted)
            try scope()
            #expect(await valid.confirm(call, recipients: [joined, pending]) == nil)
            valid.invalidate()
            #expect(throws: CallingError.noRecipient) { try scope() }
            let redirected = try verifier("redirect", Data([1,2,3]))
            #expect(await redirected.confirm(call, recipients: [joined]) == nil)
            let unauthorized = try verifier("roster", Data([4]))
            #expect(await unauthorized.confirm(call, recipients: [joined]) == nil)
        } catch { await server.stop(); throw error }
        await server.stop()
    }

    @Test func profileWithdrawalWhileChecking() async throws {
        try await LinkedClient.with { client in
            try await Self.checkWithdrawal(client)
        }
    }

    @MainActor private static func checkWithdrawal(_ client: LinkedClient) async throws {
        let service = try CallHistoryGroupTests.makeCalling(client)
        let observer = GroupObserver(service: service, conversationId: "room", mode: .adhoc, keys: nil)
        let call = SFUAdmissionConformanceTests().room(service.rtc, observer)
        service.callsLookup["room"] = .group(call)
        defer { service.callsLookup.removeValue(forKey: "room") }
        let id = Data(repeating: 2, count: 16)
        let peer = try #require(CallingService.uuidString(id))
        let membership = try #require(call.callLinkAuthorization(for: [id]))
        let identity = IdentityKeyPair.generate().identityKey
        let address = try ProtocolAddress(name: peer, deviceId: 1)
        let store = client.account.aciStore()
        try await client.database.pool.write { db in
            _ = try store.saveIdentity(identity, for: address, context: DatabaseStoreContext(db))
        }
        // Start at the same dispatch boundary as a successfully decrypted
        // Signal message. Plaintext envelopes must never produce a witness.
        let receiver = client.receiver, account = client.account
        let incoming = try await client.database.pool.write { db -> CallMessageEnvelope in
            var envelope = Signalservice_Envelope()
            envelope.clientTimestamp = 950_000
            envelope.serverTimestamp = 950_010
            envelope.serverGuid = UUID().uuidString
            envelope.destinationServiceID = account.aci
            var body = Signalservice_Content()
            body.callMessage.opaque.data = mediaKey(room: Data(repeating: 42, count: 32), demux: 32)
            var decrypted = MessageReceiver.Decrypted(sender: peer, senderDevice: 1, content: body, sealed: true,
                                                       groupId: nil, wasEncrypted: false)
            do {
                _ = try receiver.dispatch(decrypted, envelope: envelope, db)
                Issue.record("plaintext call signal accepted")
            } catch ReceiveError.invalidEnvelope {}
            decrypted.wasEncrypted = true
            let events = try receiver.dispatch(decrypted, envelope: envelope, db)
            guard case .callMessage(let signal) = events.first else { throw Failure.unknownEvent }
            return signal
        }
        let permission = try #require(CallLinkRoster.witness(incoming, call: call, localDevice: account.deviceId,
                                                           database: client.database, now: 1_000_000))
        #expect(throws: CallingError.noRecipient) { try permission() }
        let chat = try await client.database.pool.write { db in
            let chat = try MessageStore.privateConversation(db, serviceId: peer)
            try MessageStore.setProfileSharing(db, conversationId: chat)
            return chat
        }
        try permission()
        let snapshot = try response(0)
        let gate = AsyncTestGate()
        observer.rosterVerifier = CallLinkRoster(local: Data(repeating: 1, count: 16)) {
            await gate.hold()
            return snapshot
        }
        let waiting = Task { await observer.confirm(call, recipients: [id], scope: permission) }
        do {
            try await gate.waitUntilEntered()
            try await client.database.pool.write { db in
                try MessageStore.updateConversationJSON(db, conversationId: chat) { $0["profileSharing"] = false }
            }
        } catch { await gate.release(); throw error }
        await gate.release()
        let denied = await waiting.value
        #expect(denied == nil)
        #expect(throws: CallingError.noRecipient) { try permission() }
        // The profile restriction does not suppress ordinary call signaling.
        let signaling = await observer.confirm(call, recipients: [id], scope: membership)
        try #require(signaling != nil)
        try signaling?()
        try await client.database.pool.write { db in
            try MessageStore.setProfileSharing(db, conversationId: chat)
            _ = try store.saveIdentity(IdentityKeyPair.generate().identityKey, for: address, context: DatabaseStoreContext(db))
        }
        #expect(throws: CallingError.noRecipient) { try permission() }
    }

    @Test func rosterInputValidation() throws {
        let params = CallLinkSecretParams.deriveFromRootKey(Data(repeating: 0x42, count: 16))
        let participant = Self.participant(0, 16)
        let invalid: [[String: Any]] = [
            ["participants": [participant]],
            ["conferenceId": "a", "participants": [participant, participant]],
            ["conferenceId": "a", "participants": [participant], "pendingClients": [participant]],
            ["conferenceId": "a", "participants": [Self.participant(1, 17)]],
            ["conferenceId": "a", "participants": [["demuxId": 16, "userId": "plain"]]],
            ["conferenceId": "a", "participants": [["demuxId": 16, "opaqueUserId": "unknown"]]]
        ]
        for fields in invalid {
            let body = try JSONSerialization.data(withJSONObject: fields)
            #expect(throws: (any Error).self) { try CallLinkRoster.Snapshot(body, params: params) }
        }
        let body = try JSONSerialization.data(withJSONObject: ["conferenceId": "a", "participants": [participant]] as [String: Any])
        #expect(throws: (any Error).self) {
            try CallLinkRoster.Snapshot(body, params: .deriveFromRootKey(Data(repeating: 0x43, count: 16)))
        }
    }

    @MainActor @Test func admissionSchedules() async throws {
        let schedules = try AdmissionOracle.schedules()
        try #require(schedules.count == 66)
        let members = CallLinkEndorsementTests().ciphertexts
        let ciphers = try members.map { try UuidCiphertext(contents: $0) }
        let params = CallLinkSecretParams.deriveFromRootKey(Data(repeating: 0x42, count: 16))
        let users = [Data(repeating: 0, count: 16)] + (try ciphers.map { try params.decrypt($0).serviceIdBinary })
        let server = try ServerSecretParams.generate(), wrong = try ServerSecretParams.generate()
        let day = 86_400.0
        // The helper uses wall time for final expiry. Use upcoming UTC
        // midnights and advance only the cache clock in these traces.
        let base = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / day) * day)
        let room = Data(repeating: 42, count: 32)
        let rtc = try RingRTC(endpoint: { _ in AdmissionEndpoint() })
        try rtc.setSelfUuid(users[0])
        let observer = AdmissionObserver()
        var batches = 0, individual = 0, refused = 0, observations = 0
        for (index, schedule) in schedules.enumerated() {
            await Task.yield()
            var now = base
            var cache = try CallLinkEndorsements(params: params, server: server.getPublicParams())
            let call = GroupCall(kind: .callLink, endpoint: rtc.endpoint, observer: observer, clientId: 7)
            rtc.groupCallByClientId[7] = call
            call.linkRoomId = room
            call.receiveLinkEndorsements = { bytes, ids in
                if bytes == nil && ids.isEmpty { cache.clear() }
                else { cache.receive(bytes, members: ids, now: now) }
            }
            call.linkEndorsements = { cache.endorsements(for: $0, now: now) }
            var output: ([Data], [Data], Date?)?
            call.sendLinkMessage = { _, _, ids, proofs, expiration in
                #expect(output == nil)
                output = (ids, proofs, expiration)
            }
            call.handleJoinStateChanged(.pending, demuxId: nil)
            var held: (@Sendable () throws -> Void)?
            for item in schedule.split(separator: " ") {
                let pair = item.split(separator: "=")
                try #require(pair.count == 2)
                let op = pair[0].split(separator: ".")
                switch op[0] {
                case "join":
                    call.join()
                    call.handleJoinStateChanged(.joined, demuxId: 16)
                case "approve": call.approveUser(users[try #require(Int(op[1]))])
                case "deny": call.denyUser(users[try #require(Int(op[1]))])
                case "remove": call.removeClient(16 * (try #require(UInt32(op[1])) + 1))
                case "block": call.blockClient(16 * (try #require(UInt32(op[1])) + 1))
                case "roster":
                    let devices = try op[1].filter { $0 != "-" }.map { digit -> RemoteDeviceState in
                        let user = try #require(digit.wholeNumberValue)
                        return RemoteDeviceState(.object(["userId": .bytes(users[user]), "demuxId": .int(Int64(16 * (user + 1)))]))
                    }
                    call.handleRemoteDevicesChanged(devices)
                case "issue":
                    let expiry = base.addingTimeInterval(day * (try #require(Double(op[1]))))
                    let keys = GroupSendDerivedKeyPair.forExpiration(expiry, params: op[3] == "ok" ? server : wrong)
                    let indices = try op[2].map { try #require($0.wholeNumberValue) - 1 }
                    // Duplicate member updates are rejected before verification.
                    let unique = Array(Set(indices)).sorted()
                    let bytes = GroupSendEndorsementsResponse.issue(groupMembers: unique.map { ciphers[$0] }, keyPair: keys).serialize()
                    rtc.handle(.object(["type": .string("receiveCallLinkEndorsements"), "clientId": .int(7),
                        "serialized": .bytes(bytes), "memberCiphertexts": .array(indices.map { .bytes(members[$0]) })]))
                case "malformed":
                    rtc.handle(.object(["type": .string("receiveCallLinkEndorsements"), "clientId": .int(7),
                        "serialized": .bytes(Data()), "memberCiphertexts": .array([.bytes(members[0])])]))
                case "clear": call.receiveLinkEndorsements?(nil, [])
                case "hold":
                    let ids = try op[1].map { users[try #require($0.wholeNumberValue)] }
                    held = call.callLinkAuthorization(for: ids)
                case "advance": now.addTimeInterval(day * (try #require(Double(op[1]))))
                case "leave": call.leave()
                default: throw Failure.unknownEvent
                }
                let epoch = cache.expiration.map { Int($0.timeIntervalSince(base) / day) } ?? 0
                let stored = (1...3).map { cache.endorsements(for: [users[$0]], now: now) == nil ? "-" : String($0) }.joined()
                var routes = ""
                for (probe, targets) in Self.probes.enumerated() {
                    let ids = targets.map { users[$0] }
                    // CallMessage.group_call_message.group_id. Last probe uses a different room.
                    let message = Self.mediaKey(room: probe == Self.probes.count - 1 ? Data(repeating: 43, count: 32) : room, demux: 16)
                    output = nil
                    rtc.handle(.object(["type": .string("sendCallLinkMessage"), "clientId": .int(7),
                        "message": .bytes(message), "recipientIds": .array(ids.map { .bytes($0) })]))
                    guard let (delivered, proofs, expiration) = output else {
                        routes += "-"; refused += 1
                        continue
                    }
                    try #require(delivered == ids)
                    if let expiration {
                        try #require(proofs.count == ids.count)
                        let token = try GroupSendFullToken(contents: cache.token(for: proofs, expiration: expiration, now: now))
                        let keys = GroupSendDerivedKeyPair.forExpiration(expiration, params: server)
                        try token.verify(userIds: ids.map { try Aci.parseFrom(serviceIdBinary: $0) }, now: now, keyPair: keys)
                        routes += "G"; batches += 1
                    } else {
                        try #require(proofs.isEmpty)
                        routes += "I"; individual += 1
                    }
                }
                let live = held.map { (try? $0()) != nil } ?? false
                let result = "\(epoch):\(stored):\(routes):\(live ? 1 : 0)"
                try #require(result == String(pair[1]), "schedule \(index) at \(item), Swift \(result)")
                observations += 1
            }
        }
        #expect(batches > 0 && individual > 0 && refused > 0)
        print("SFU admission: \(observations) observations, \(batches) verified batches, \(individual) individual routes, \(refused) refused")
    }
}
