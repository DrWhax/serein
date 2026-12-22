import Foundation
import GRDB
import LibSignalClient
import SignalProtos
import Testing
@testable import SignalCore

@Suite(.enabled(if: SystemOracle.available, "build the oracle: Tools/verify-system.sh"))
struct DispatchTests {
    private struct Fixture {
        let database: SignalDatabase
        let url: URL
        let me = LinkAndSyncUnitTests.account()
        let peer = UUID().uuidString.lowercased()
        let sender: MessageSender

        init() throws {
            (database, url) = try LinkedClient.temporaryDatabase()
            let net = Net(env: .staging, userAgent: "SignalSafe-Tests", buildVariant: .production)
            sender = MessageSender(account: me, database: database, socket: SocketManager(net: net), trustRoots: [])
            try database.pool.write { try me.save($0) }
        }

        func close() {
            try? database.pool.close()
            try? FileManager.default.removeItem(at: url)
        }
    }

    @Test func requestProjection() throws {
        let f = try Fixture()
        defer { f.close() }
        var cases = [String](), results = [String]()
        for n in 0..<32 {
            for count in [0, 1, 4, 7] {
                let peer = n & 1 == 0 ? f.me.aci : f.peer
                let payload = OutgoingPayload(content: .init(), timestamp: 4_000_000_000 + UInt64(n),
                                              urgent: n & 4 != 0, online: n & 2 != 0, story: n & 8 != 0)
                let devices = (0..<count).map { i in
                    MessageSender.DeviceMessage(type: i % 3 + 1, destinationDeviceId: UInt32(i % 4 + 1),
                        destinationRegistrationId: UInt32(700 + i), content: Data([UInt8(200 + i)]).base64EncodedString())
                }
                let attempt = MessageSender.DirectAttempt(peer: peer, payload: payload, ids: [], messages: devices,
                    identity: nil, accessKey: n & 16 == 0 ? nil : Data([9]), story: payload.story && peer != f.me.aci, scope: nil)
                let request = try attempt.request(f.sender)
                let path = "/v1/messages/" + peer
                try #require(request.path == path || request.path == path + "?story=true")
                let header: Int
                switch request.anonymousHeaders {
                case nil: header = 0
                case [:]: header = 1
                case ["unidentified-access-key": "CQ=="]: header = 9
                default: throw Failure.unexpected
                }
                let json = try #require(JSONSerialization.jsonObject(with: request.body) as? [String:Any])
                try #require(Set(json.keys) == ["timestamp","online","urgent","messages"])
                let time = try #require(json["timestamp"] as? UInt64)
                let online = try #require(json["online"] as? Bool)
                let urgent = try #require(json["urgent"] as? Bool)
                let messages = try #require(json["messages"] as? [[String:Any]])
                var fields = ["\(peer == f.me.aci ? 0 : 1) \(request.path != path) \(header) \(time) \(online) \(urgent)"]
                for m in messages {
                    try #require(Set(m.keys) == ["type","destinationDeviceId","destinationRegistrationId","content"])
                    let t = try #require(m["type"] as? Int)
                    let d = try #require(m["destinationDeviceId"] as? UInt32)
                    let r = try #require(m["destinationRegistrationId"] as? UInt32)
                    let encoded = try #require(m["content"] as? String)
                    let data = try #require(Data(base64Encoded: encoded))
                    try #require(data.count == 1)
                    fields.append("\(t),\(d),\(r),\(data[0])")
                }
                results.append(fields.joined(separator: " "))
                cases.append("0 \(n) \(count)")
            }
        }
        #expect(try SystemOracle.replay(cases, mode: "dispatch") == results)
    }

    @Test func groupProjection() throws {
        let peers = (0..<3).map { _ in UUID().uuidString.lowercased() }
        let expected = try SystemOracle.replay((0..<512).map { "1 \($0)" }, mode: "dispatch")
        for n in 0..<512 {
            let grouped = peers.enumerated().map { p, peer in
                (peer, [UInt32(1), 2].filter { d in n & (1 << (2*p + Int(d) - 1)) != 0 })
            }
            let gone = peers.indices.filter { n & (1 << (6 + $0)) != 0 }.map { peers[$0] }
            let audience = GroupSender.Audience(devices: grouped)
            try #require(audience.peers == peers)
            let addresses = try audience.addresses().map { address in
                let index = try #require(peers.firstIndex(of: address.name))
                return String(index * 10 + Int(address.deviceId))
            }
            let log = try SendLog.accepted(audience.devices, excluding: gone).flatMap { peer, ids in
                let index = try #require(peers.firstIndex(of: peer))
                return ids.map { String(index * 10 + Int($0)) }
            }
            try #require(addresses.joined(separator: ",") + "/" + log.joined(separator: ",") == expected[n])
        }
    }

    @Test func transcriptCarriers() async throws {
        let f = try Fixture()
        defer { f.close() }
        let expected = try SystemOracle.replay((0..<24).map { "2 \($0)" }, mode: "dispatch")
        for n in 0..<24 {
            var content = Signalservice_Content()
            content.syncMessage.sent.timestamp = 17
            if n & 1 != 0 { content.syncMessage.sent.message.profileKey = Data(repeating: 1, count: 32) }
            if n & 2 != 0 { content.syncMessage.sent.editMessage.dataMessage.profileKey = Data(repeating: 2, count: 32) }
            if n & 4 != 0 { content.syncMessage.sent.storyMessage.profileKey = Data(repeating: 3, count: 32) }
            let recipient: String? = [f.me.aci, f.peer, nil][n / 8]
            let decoded = try Signalservice_Content(serializedBytes: content.serializedBytes() as Data)
            let payload = OutgoingPayload(content: decoded, timestamp: 17)
            #expect(payload.hasTranscriptProfileKey == (n % 8 != 0))
            let allowed: Bool
            do {
                let prepared = try await f.sender.preparingProfile(payload, to: recipient)
                let wire = try Signalservice_Content(serializedBytes: prepared.content.serializedBytes() as Data)
                #expect(wire == content)
                allowed = true
            } catch JobError.permanent { allowed = false }
            #expect(String(allowed) == expected[n])
        }
    }

    private enum Failure: Error { case unexpected }

    @Test func transportCuts() async throws {
        let f = try Fixture()
        defer { f.close() }
        let peer = f.peer
        let attempt = MessageSender.DirectAttempt(peer: peer, payload: .init(content: .init(), timestamp: 17),
            ids: [], messages: [.init(type: 1, destinationDeviceId: 1, destinationRegistrationId: 7, content: "AQ==")],
            identity: nil, accessKey: nil, story: false, scope: nil)
        let wire = try attempt.request(f.sender)
        let expected = try SystemOracle.replay((0..<16).map { "3 \($0)" }, mode: "dispatch")
        for n in 0..<16 {
            var submitted = [Data]()
            for i in 0..<4 {
                let allowed = n & (1 << i) != 0
                _ = try await f.database.pool.write {
                    try BlockedList.serviceIds.set($0, peer, blocked: !allowed, at: Int64(1 + 4*n + i))
                }
                do {
                    try SocketManager.authorizeSubmission(wire.authorize)
                    try #require(allowed)
                    submitted.append(wire.body)
                } catch JobError.permanent { try #require(!allowed) }
            }
            #expect(String(submitted.count) == expected[n])
            #expect(submitted.allSatisfy { $0 == wire.body })
        }
        let gate = AsyncTestGate()
        let cancelled = Task {
            await gate.hold()
            try SocketManager.authorizeSubmission(wire.authorize)
        }
        try await gate.waitUntilEntered()
        cancelled.cancel()
        await gate.release()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }
}
