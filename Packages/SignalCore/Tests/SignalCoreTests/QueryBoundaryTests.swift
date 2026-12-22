import Foundation
import GRDB
import Testing
@testable import SignalCore

struct QueryBoundaryTests {
    @Test(.enabled(if: SystemOracle.available)) func sendLogJoin() throws {
        let peers = [UUID().uuidString.lowercased(), UUID().uuidString.lowercased(), UUID().uuidString.lowercased()]
        var inputs: [String] = [], actual: [String] = []
        try withStore { pool in
            for legacy in 0...3 {
                try pool.write { db in
                    try db.execute(sql: "DELETE FROM sendLogPayloads")
                    var ids: [Int64] = []
                    for i in 1...3 {
                        let id = try SendLog.record(db, timestamp: i == 3 ? 101 : 100, contentHint: 0,
                            proto: Data([UInt8(i)]), urgent: i != 2, recipient: peers[i == 3 ? 1 : 0],
                            devices: i == 2 ? [1,2] : [1], messageIds: [], now: 101,
                            groupId: Data([UInt8(6+i)]), story: i != 2)
                        ids.append(id)
                    }
                    try db.execute(sql: "UPDATE sendLogPayloads SET urgent=NULL WHERE id=?", arguments: [ids[0]])
                    if legacy != 0 {
                        try db.execute(sql: "DELETE FROM serein_sendLogAuthorization WHERE payloadId=?",
                                       arguments: [ids[legacy-1]])
                    }
                    for (peerIndex,peer) in peers.enumerated() {
                        for device: UInt32 in [1,2,3] {
                            for time: UInt64 in [99,100,101] {
                                for cutoff: Int64 in [99,100,101,102] {
                                    inputs.append("\(peerIndex+1) \(device) \(time) \(cutoff) \(legacy)")
                                    guard let row = try SendLog.find(db, recipient: peer, deviceId: device,
                                        timestamp: time, now: SendLog.maxAge + cutoff) else {
                                        actual.append("-")
                                        continue
                                    }
                                    let index = try #require(ids.firstIndex(of: row.id))
                                    actual.append("\(index+1) \(row.urgent ? 1 : 0) \(row.groupId?.first ?? 0) \(row.story ? 1 : 0)")
                                }
                            }
                        }
                    }
                }
            }
        }
        try #require(inputs.count == 432)
        #expect(try SystemOracle.replay(inputs, mode: "sendlog") == actual)
    }

    @Test func swiftFieldLayout() throws {
        typealias Stored = ConversationState.Timer
        #expect(MemoryLayout<Stored>.size == 12)
        #expect(MemoryLayout<Stored>.stride == 12)
        #expect(MemoryLayout<Stored>.alignment == 4)
        #expect(MemoryLayout<Stored>.offset(of: \.seconds) == 0)
        #expect(MemoryLayout<Stored>.offset(of: \.version) == 8)
        // Never inspect padding or the payload bytes of a nil UInt32?.
        let t = Stored(seconds: 0x11223344, version: 0x55667788)
        withUnsafeBytes(of: t) { raw in
            let a = unsafe Array(raw[0...4])
            #expect(a == [0x44,0x33,0x22,0x11,0])
            let b = unsafe Array(raw[8...11])
            #expect(b == [0x88,0x77,0x66,0x55])
        }
    }

    private func withStore(_ body: (DatabasePool) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try SignalDatabase(url: root.appendingPathComponent("db"), key: SignalCrypto.randomBytes(32))
        defer { try? store.pool.close() }
        try body(store.pool)
    }

    @Test(.enabled(if: SystemOracle.available)) func receiptTransactions() throws {
        enum Abort: Error { case rollback }
        let kinds: [ReceiptKind] = [.delivery, .read, .viewed]
        let statuses = ["Sent", "Delivered", "Read", "Viewed", "Skipped"]
        var inputs: [String] = [], results: [String] = []
        try withStore { pool in
            let peer = UUID().uuidString.lowercased()
            let chat = try pool.write { try MessageStore.privateConversation($0, serviceId: peer) }
            for mask in 0..<4 { for rank in 1...3 { for commit in [0,1] {
                let ids = try pool.write { db in
                    try db.execute(sql: "DELETE FROM messages")
                    var ids: [String] = []
                    for time: UInt64 in [7,9] {
                        for type in ["outgoing","story","incoming"] {
                            for index in 0...5 {
                                let states = index == 5 ? ["other":["status":"Sent"]] : [chat:["status":statuses[index]]]
                                ids.append(try MessageStore.insert(db, .init(conversationId: chat, type: type, body: "test",
                                    sentAt: time, source: nil, sourceDevice: 1, serverGuid: nil, serverTimestamp: nil,
                                    unidentified: false, extra: ["sendStateByConversationId":states])))
                            }
                        }
                    }
                    return ids
                }
                let messages = mask & 1, stories = mask >> 1
                inputs.append("0 \(messages) \(stories) \(rank) \(commit)")
                var counts: [Int] = []
                do {
                    try pool.write { db in
                        for _ in 0..<2 {
                            counts.append(try MessageStore.applyReceipt(db, kind: kinds[rank-1], from: peer,
                                timestamps: [7], includeMessages: messages == 1, includeStories: stories == 1))
                        }
                        if commit == 0 { throw Abort.rollback }
                    }
                } catch Abort.rollback { try #require(commit == 0) }
                let durable = try pool.read { db in
                    try ids.map { id -> Int in
                        let raw = try #require(try String.fetchOne(db, sql: "SELECT json FROM messages WHERE id=?", arguments: [id]))
                        let states = try #require(try MessageStore.jsonObject(raw)["sendStateByConversationId"] as? [String:[String:Any]])
                        guard let row = states[chat] else {
                            try #require(states["other"]?["status"] as? String == "Sent")
                            return 5
                        }
                        let status = try #require(row["status"] as? String)
                        return try #require(statuses.firstIndex(of: status))
                    }
                }
                results.append((counts + durable).map(String.init).joined(separator: " "))
            }}}
        }
        try #require(inputs.count == 24)
        #expect(try SystemOracle.replay(inputs, mode: "queries") == results)
    }

    @Test(.enabled(if: SystemOracle.available)) func profileQueryRows() throws {
        let peer = UUID().uuidString.lowercased(), other = UUID().uuidString.lowercased()
        var inputs: [String] = [], results: [String] = []
        try withStore { pool in
            try pool.write { db in
                for kind in 0...4 { for share in 0...3 { for mask in 0..<16 {
                    let hidden = mask & 1, owner = (mask >> 1) & 1, key = (mask >> 2) & 1, blocked = mask >> 3
                    try db.execute(sql: "DELETE FROM conversations")
                    if kind != 0 {
                        var state: [String:Any] = [:]
                        if share == 1 { state["profileSharing"] = NSNull() }
                        if share >= 2 { state["profileSharing"] = share == 3 }
                        if hidden == 1 { state["removalStage"] = NSNull() }
                        let service: String? = kind == 3 ? nil : (kind == 4 ? other : peer)
                        try db.execute(sql: "INSERT INTO conversations (id,json,type,serviceId) VALUES (?,?,?,?)",
                            arguments: ["row",try MessageStore.jsonString(state),kind == 2 ? "group" : "private",service])
                    }
                    try BlockedList.serviceIds.set(db, peer, blocked: blocked == 1, at: Int64(inputs.count + 1))
                    let allowed = try MessageSender.mayShareProfile(db, peer: peer, owner: owner == 1, key: key == 1)
                    inputs.append("1 \(kind) \(share) \(hidden) \(owner) \(key) \(blocked)")
                    results.append(allowed ? "1" : "0")
                }}}
            }
        }
        try #require(inputs.count == 320)
        #expect(try SystemOracle.replay(inputs, mode: "queries") == results)
    }
}
