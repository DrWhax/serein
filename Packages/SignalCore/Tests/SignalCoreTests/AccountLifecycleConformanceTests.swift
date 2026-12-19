// Verification/Queue/Queue/LifecycleCases.lean. A real queue drains on the same
// database the replacement queue will open. The server flow is covered in UnlinkTests.
import Foundation
import GRDB
import LibSignalClient
import Testing
@testable import SignalCore

@Suite(.serialized, .enabled(if: QueueOracle.available, "build the oracle: Tools/verify-queue.sh"))
struct AccountLifecycleConformanceTests {
    @Test func workerHandoff() async throws {
        let cases = ["shutdown", "unlink", "residue"].flatMap { mode in
            ["ok", "perm", "retry", "cancel"].map { (mode, $0) }
        }
        let input = cases.map { "\($0.0) \($0.1)\n" }.joined()
        let expected = try QueueOracle.call(["lifecycle"], input: input).split(separator: "\n").map(String.init)
        try #require(expected.count == cases.count)
        for (i, (mode, outcome)) in cases.enumerated() {
            let actual = try await QueueRig.withDatabase { db in
                try await exercise(db, mode: mode, outcome: outcome)
            }
            #expect(actual == expected[i], "\(mode) \(outcome)")
        }
    }

    private func exercise(_ database: SignalDatabase, mode: String, outcome: String) async throws -> String {
        let unlink = mode != "shutdown"
        let me = UUID().uuidString.lowercased(), peer = UUID().uuidString.lowercased()
        let account = Account(aci: me, pni: nil, number: "+14155550100", deviceId: 2, password: "first", deviceName: "rig",
            aciIdentity: .generate(), pniIdentity: nil, aciRegistrationId: 1, pniRegistrationId: nil, profileKey: nil,
            masterKey: nil, accountEntropyPool: nil, readReceipts: false)
        let message = try await database.pool.write { db in
            try account.save(db)
            try Items.set(db, "blocked-uuids", [peer])
            let conversation = try MessageStore.privateConversation(db, serviceId: peer)
            return try MessageStore.insert(db, .init(conversationId: conversation, type: "outgoing", body: "before",
                sentAt: 1, source: me, sourceDevice: 2, serverGuid: nil, serverTimestamp: nil, unidentified: false))
        }
        let old = try await QueueRig(database: database)
        let drained: String
        do {
            try await old.step("enqueue.7")
            try await old.step("enqueue.8")
            try await old.step("start")
            let busy = try await old.settle()
            try #require(busy.held == 7)
            try await old.step("stopwait")
            let stopping = try await old.settle()
            try #require(stopping.draining == 1 && stopping.held == 7 && stopping.returned == 0)
            try await old.step("ret.\(outcome)")
            let stopped = try await old.settle()
            try #require(!stopped.loop && stopped.returned == 1 && stopped.draining == 0)
            drained = stopped.db.map(String.init).joined(separator: ",")
        } catch {
            await old.finish()
            throw error
        }
        await old.finish()

        func diskCode() async throws -> String {
            let jobs = try old.dbJobs().map(String.init).joined(separator: ",")
            return try await database.pool.read { db in
                let stored = try Account.load(db)
                let owner = try Unlinking.previousAci(db)
                try #require(owner == me)
                let unlinked = try Unlinking.isUnlinked(db)
                #expect(unlinked == (stored == nil))
                let link: String
                if let stored {
                    #expect(stored.aci == me)
                    link = stored.password == "first" ? "0" : stored.password == "second" ? "1" : "unexpected"
                } else { link = "-" }
                let history = try Int.fetchOne(db, sql: "SELECT count(*) FROM messages WHERE id = ? AND body = 'before'",
                                               arguments: [message]) ?? 0
                let blocks = try Items.get(db, "blocked-uuids", as: [String].self)
                #expect(blocks == [peer])
                return "owner=1 link=\(link) jobs=[\(jobs)] history=\(history) blocks=\(blocks?.count ?? 0)"
            }
        }

        if unlink { try await database.pool.write { try Unlinking.removeAllConfiguration($0) } }
        let disk = try await diskCode()
        if unlink {
            // Seed a leftover row to test prepareRelink independently of removeAllConfiguration.
            if mode == "residue" {
                _ = try await database.pool.write { try JobQueue.insert($0, queueType: "rig", payload: RigJob(j: 9)) }
                try #require(try old.dbJobs() == [9])
            }
            try await database.pool.write { db in
                try Unlinking.prepareRelink(db)
                var replacement = account
                replacement.password = "second"
                replacement.aciIdentity = .generate()
                try replacement.save(db)
            }
        }
        let next = try await diskCode()
        let fresh = try await QueueRig(database: database)
        do {
            try await fresh.step("start")
            let started = try await fresh.settle()
            try #require(started.waiting || started.held != nil)
            try await fresh.step("enqueue.7")
            let queued = try await fresh.settle()
            let held = started.held.map(String.init) ?? "-"
            let again = queued.held.map(String.init) ?? "-"
            await fresh.finish()
            return "drained=[\(drained)] \(disk) / \(next) held=\(held) enqueue=\(again)"
        } catch {
            await fresh.finish()
            throw error
        }
    }
}
