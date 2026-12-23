import Foundation
import GRDB
import LibSignalClient
import LinkPreviewFetcher
import LinkPreviewParser
import MediaXPCInterface
@testable import MessageParsing
import SignalProtos
import SignalText
import SwiftProtobuf
import Synchronization
import Testing
import WebFetch
@testable import SignalCore

@Suite(.enabled(if: SystemOracle.available, "build the System oracle"))
struct BoundaryChecksTests {
    private func replay(_ cases: [String]) throws -> [String] {
        try SystemOracle.replay(cases, mode: "boundaries")
    }

    private struct Reply: StructuredMessageParser {
        let values: [ProtoTree]
        func trees(_ kind: MessageParseKind, _ bytes: Data, source: String) throws -> [ProtoTree] { values }
    }

    @Test func typedReplies() throws {
        let expected = try replay((0..<24).map { "reply \($0)" })
        for n in 0..<24 {
            var tree = ProtoTree()
            tree.nodes.append(.init(parent: 0, field: 1, kind: .message))
            let field = ProtoTree.Node(parent: n & 1 == 0 ? 1 : 2, field: 7,
                                       kind: n & 4 == 0 ? .varint : .bytes)
            tree.nodes.append(field)
            if n & 2 != 0 { tree.nodes.append(field) }
            let parser = Reply(values: Array(repeating: tree, count: n/8))
            let message = try? parser.content(Data(), source: "fixture")
            #expect(String(message != nil) == expected[n])
            if let message { #expect(message.dataMessage.hasTimestamp && message.dataMessage.timestamp == 0) }
        }
    }

    @Test func parserReplyBudget() throws {
        let fields: [UInt32] = [0,1,18999,19000,19999,20000,ProtoTree.Limits.maxField,ProtoTree.Limits.maxField+1]
        var inputs = [String](), results = [String]()
        for depth in [0,1,63,64] {
            var prefix = ProtoTree()
            for i in 0..<depth { prefix.nodes.append(.init(parent: UInt32(i), field: 1, kind: .message)) }
            for n in 0..<128 {
                guard let kind = ProtoTree.Kind(rawValue: UInt8(n % 8)), depth != 0 || n & 64 == 0 else { continue }
                for field in fields {
                    var tree = prefix
                    if n & 64 != 0 { tree.nodes[depth].k = .bytes }
                    let parent = UInt32(n & 8 == 0 ? depth : depth+1)
                    tree.nodes.append(.init(parent: parent, field: field, kind: kind,
                        bits: n & 16 == 0 ? 0 : 1 << 32, bytes: n & 32 == 0 ? Data() : Data([9])))
                    let accepted = try? tree.validated()
                    if let accepted { try #require(accepted.children[depth] == [depth+1]) }
                    inputs.append("tree \(n) \(field) \(depth)")
                    results.append(String(accepted != nil))
                }
            }
        }
        for nodes in 3...5 { for bytes in 0...5 { for a in 0...3 { for b in 0...3 {
            let trees = [a,b].map { count -> ProtoTree in
                var tree = ProtoTree()
                tree.nodes.append(.init(parent: 0, field: 1, kind: .bytes, bytes: Data(count: count)))
                return tree
            }
            inputs.append("budget \(nodes) \(bytes) \(a) \(b)")
            results.append(String((try? ProtoTree.validateBudget(trees, maxNodes: nodes, maxBytes: bytes)) != nil))
        }}}}
        let expected = try replay(inputs)
        for i in inputs.indices { try #require(results[i] == expected[i], "\(inputs[i])") }
    }

    @Test func nestedProjection() throws {
        let expected = try replay((0..<32).map { "nested \($0)" })
        let unknown = Data([0xf8,0x7f,0x01])
        for n in 0..<32 {
            var source = Signalservice_Content()
            var msg = Signalservice_DataMessage()
            if n & 1 != 0 { msg.timestamp = 0 }
            if n & 2 != 0 {
                var q = Signalservice_DataMessage.Quote()
                if n & 4 != 0 { q.id = 0 }
                msg.quote = q
            }
            if n & 16 != 0 {
                msg.bodyRanges = [4,1,4].map { offset in
                    var r = Signalservice_BodyRange()
                    r.start = UInt32(offset)
                    r.length = 1
                    r.style = .bold
                    return r
                }
            }
            source.dataMessage = msg
            let known = source
            if n & 8 != 0 {
                try source.merge(serializedBytes: unknown)
                try source.dataMessage.merge(serializedBytes: unknown)
                if msg.hasQuote { try source.dataMessage.quote.merge(serializedBytes: unknown) }
                if !msg.bodyRanges.isEmpty { try source.dataMessage.bodyRanges[0].merge(serializedBytes: unknown) }
                #expect(source != known)
            }
            let data: Data = try source.serializedBytes()
            let reply = try InProcessMessageParser().content(data, source: "nested")
            #expect(reply == known)
            let d = reply.dataMessage
            let order = d.bodyRanges.map { String($0.start) }.joined(separator: ",")
            #expect("\(d.hasTimestamp) \(d.hasQuote) \(d.quote.hasID) \(order)." == expected[n])
        }
    }

    @Test func groupActionHistories() throws {
        let (keys,initial,_) = try GroupActionTests.setup()
        let peer = GroupActionTests.bob, us = GroupActionTests.us
        let cipher = try GroupCipher(keys)
        // Request approval competing with denial, role changes, removal,
        // invitation, ban, unban and revoke. Repeat stale and gapped revisions.
        let paths = [[0,11,2,3,4,6,8,5], [1,10,6,7,8,5,6,7], [0,2,13,24,4,5,6,7],
                     [1,6,7,6,8,5,6,7], [0,3,2,3,2,4,6,7], [8,5,6,7,8,5,6,8]]
        let traces = paths.flatMap { path in
            [path] + path.indices.flatMap { i in [10,20].map { tag in
                var trace = path
                trace.insert(tag + path[i], at: i)
                return trace
            }}
        }
        let expected = try replay(traces.map { "group " + $0.map(String.init).joined(separator: " ") })
        for (j,trace) in traces.enumerated() {
            var state = initial
            var results = [String]()
            for e in trace {
                let b = try GroupActionBuilder(keys: keys, state: state, ourAci: us, serverPublicParams: Data())
                var wire: GroupActions
                switch e % 10 {
                case 0: wire = try b.approveRequest(peer)
                case 1: wire = try b.denyRequest(peer)
                case 2: wire = try b.modifyRole(peer, role: GroupRole.administrator)
                case 3: wire = try b.modifyRole(peer, role: GroupRole.default)
                case 4: wire = try b.deleteMember(peer)
                case 5: wire = try b.unban(peer)
                case 6: wire = try #require(try b.addMembers([(peer,nil)], now: 11))
                case 7: wire = try b.deletePending([peer])
                default: wire = try b.ban(peer)
                }
                if e / 10 == 1 { wire.version -= 1 }
                if e / 10 == 2 { wire.version += 1 }
                let decoded = try GroupActions(serializedBytes: wire.serializedBytes() as Data)
                var delta = try cipher.decryptActions(decoded)
                delta.sourceServiceId = us
                if GroupChangeApply.follows(state.revision, delta.version) {
                    state = GroupChangeApply.apply(delta, to: state, ourAci: us).state
                }
                let role = state.member(peer)?.role ?? 0
                let invite = state.pendingMembersV2.first { $0.serviceId == peer }?.role ?? 0
                results.append("\(state.revision),\(role),\(invite),\(state.isPendingApproval(peer)),\(state.isBanned(peer))")
            }
            try #require(results.joined(separator: "/") == expected[j], "group trace \(trace)")
        }
    }

    @Test func independentWriteBack() throws {
        let expected = try replay((0..<64).map { "storage \($0)" })
        let (database,url) = try LinkedClient.temporaryDatabase()
        defer { try? database.pool.close(); try? FileManager.default.removeItem(at: url) }
        try database.pool.write { db in
            let chats = try (0..<2).map { _ in try MessageStore.privateConversation(db, serviceId: UUID().uuidString.lowercased()) }
            let serverIDs = ["upload-a","upload-b"]
            for n in 0..<64 {
                try db.inSavepoint {
                    func flag(_ i: Int) -> Bool { n & (1 << i) != 0 }
                    var sent = [String:Data]()
                    var current = [StorageLocalEntry]()
                    for i in chats.indices {
                        let owner = StorageOwner.conversation(chats[i])
                        let key = serverIDs[i]
                        var record = Signalservice_StorageRecord()
                        record.contact.blocked = false
                        if flag(i+2) { sent[key] = try record.serializedData() }
                        record.contact.blocked = flag(i)
                        try MessageStore.updateConversationJSON(db, conversationId: chats[i]) {
                            $0["needsStorageServiceSync"] = flag(i+4)
                            $0["note"] = "local-\(i)"
                        }
                        if sent[key] != nil { try owner.setUploaded(db, storageID: key, version: 2) }
                        current.append(StorageLocalEntry(type: .contact, owner: owner, storageID: key, storageVersion: 2,
                                                         needsSync: flag(i+4), record: record))
                    }
                    func jobs() throws -> Int {
                        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM jobs WHERE queueType=?",
                                         arguments: [StorageService.uploadQueueType]) ?? 0
                    }
                    let before = try jobs()
                    try StorageWriteBack.reconcileUpload(db, current: current.reversed(), sent: sent)
                    let added = try jobs() - before
                    try #require(added == 0 || added == 1)
                    let dirty = try chats.enumerated().map { i,id in
                        let row = try #require(try StorageLocal.conversation(db, id: id))
                        #expect(row.json["note"] as? String == "local-\(i)")
                        return row.needsSync
                    }
                    try #require("\(dirty[0]) \(dirty[1]) \(added == 1)" == expected[n], "write \(n)")
                    return .rollback
                }
            }
        }
    }

    private struct Retry: Error {}

    @Test func retainedJobs() async throws {
        let expected = try replay((0..<256).map { "job \($0)" })
        let (database,url) = try LinkedClient.temporaryDatabase()
        defer { try? database.pool.close(); try? FileManager.default.removeItem(at: url) }
        let me = LinkAndSyncUnitTests.account()
        let payload = ConversationJob.normalMessage(conversationId: "chat", messageId: "old")
        for n in 0..<256 {
            let policy = RetryPolicy(maxAttempts: n & 128 == 0 ? 2 : 1, baseDelay: .seconds(10))
            let queue = JobQueue(database: database, owner: me, policy: policy)
            let outcome = n / 32 % 4
            let failures = Mutex(0)
            let gate = AsyncTestGate()
            await queue.register(ConversationJob.queueType, handler: { job in
                let decoded = try job.decode(ConversationJob.self)
                try #require(decoded.messageId == "old" && decoded.conversationId == "chat")
                await gate.hold()
                switch outcome {
                case 1: throw JobError.permanent("test")
                case 2: throw Retry()
                case 3: try Task.checkCancellation()
                default: break
                }
            }, onFailure: { _,_ in failures.withLock { $0 += 1 } })
            let id = try await database.pool.write { db in
                try me.save(db)
                try db.execute(sql: "DELETE FROM jobs")
                return try JobQueue.insert(db, queueType: ConversationJob.queueType, payload: payload)
            }
            let picked = try await queue.nextJob()
            let held = try #require(picked.0)
            #expect(held.id == id)
            let worker = Task { await queue.execute(held) }
            do { try await gate.waitUntilEntered() }
            catch { await gate.release(); throw error }
            try await database.pool.write { db in
                if n & 1 != 0 {
                    var replacement = me
                    replacement.deviceId += 1
                    try replacement.save(db)
                }
                if n & 2 != 0 { try db.execute(sql: "UPDATE jobs SET id='replacement'") }
                if n & 4 != 0 { try db.execute(sql: "UPDATE jobs SET queueType='different'") }
                if n & 8 != 0 { try db.execute(sql: "UPDATE jobs SET timestamp=timestamp+1") }
                if n & 16 != 0 { try db.execute(sql: "UPDATE jobs SET data='{}'") }
            }
            if outcome == 3 { worker.cancel() }
            await gate.release()
            await worker.value
            let count = try await queue.pendingCount()
            try #require(String(count == 1) == expected[n], "job \(n)")
            let failed = outcome == 1 || (outcome == 2 && n & 128 != 0)
            #expect(failures.withLock { $0 } == (failed && count == 0 ? 1 : 0))
            if n & 1 != 0 {
                let retired = try await queue.nextJob()
                #expect(retired.0 == nil)
            }
        }
    }

    @Test func persistedRetry() async throws {
        let file = try TemporaryFile(Data())
        defer { file.remove() }
        let url = file.url.deletingLastPathComponent().appendingPathComponent("queue.sqlite")
        let key = SignalCrypto.randomBytes(32)
        let me = LinkAndSyncUnitTests.account()
        let db = try SignalDatabase(url: url, key: key)
        let original = ConversationJob.normalMessage(conversationId: "c", messageId: "m")
        try await db.pool.write { d in
            try me.save(d)
            _ = try JobQueue.insert(d, queueType: ConversationJob.queueType, payload: original)
        }
        let queue = JobQueue(database: db, owner: me, policy: .init(maxAttempts: 2, baseDelay: .seconds(100)))
        await queue.register(ConversationJob.queueType) { _ in throw Retry() }
        let first = try await queue.nextJob()
        let held = try #require(first.0)
        await queue.execute(held)
        let backoff = try await queue.nextJob()
        #expect(backoff.0 == nil && backoff.1 != nil)
        try db.pool.close()
        let reopened = try SignalDatabase(url: url, key: key)
        defer { try? reopened.pool.close() }
        let resumed = JobQueue(database: reopened, owner: me)
        await resumed.register(ConversationJob.queueType) { job in
            let item = try job.decode(ConversationJob.self)
            #expect(item.messageId == "m")
        }
        _ = try await DevicePasswords(database: reopened).begin()
        let after = try await resumed.nextJob()
        try #require(after.0 == held)
        await resumed.execute(held)
        #expect(try await resumed.pendingCount() == 0)
    }

    @Test func extractedBoundaries() throws {
        for value: Bool? in [nil, false, true] {
            #expect(StorageLocal.fromOptionalBool(StorageLocal.toOptionalBool(value)) == value)
        }
        #expect(StorageLocal.fromOptionalBool(.UNRECOGNIZED(71)) == nil)
        let high = Int64(StorageLocal.maxSafeDate)
        for value: Int64? in [nil,.min,-1,0,1,high-1,high,high+1,.max] {
            let actual = StorageLocal.muteToProto(value)
            let positive = max(0,value ?? 0)
            #expect(actual == UInt64(positive >= high ? Int64.max : positive))
        }
        let values = [Int.min,-1,0,1,6,11,Int.max]
        for start in values { for length in values { for size in values {
            let (end, overflow) = start.addingReportingOverflow(length)
            let expected = start >= 0 && length > 0 && !overflow && end <= size
            #expect(MessageBodyRange.fits(start: start, length: length, bodyLength: size) == expected)
        }}}
    }

    // No network access: both the resolver and transport are scripted.
    private final class Pages: WebTransport {
        let mode: Int
        let length: Int?
        let calls = Mutex([URL]())
        init(_ mode: Int, length: Int? = nil) { self.mode = mode; self.length = length }
        func request(_ method: String, _ url: URL, headers: [String:String], limit: Int) async throws -> WebResponse {
            let index = calls.withLock { urls in urls.append(url); return urls.count }
            let page = Data("<!doctype html><html><head><title>Example title</title></head></html>".utf8)
            var headers = ["content-type":"text/html", "content-length":String(page.count)]
            var status = 200
            if let length {
                if index < length { status = 301; headers["location"] = "/\(index)" }
            } else if index == 1 {
                status = 302
                headers["location"] = mode & 16 != 0 ? "http://signal.org/b" : "https://signal.org/b"
            } else if mode & 128 != 0 {
                status = 307
                headers["location"] = "https://www.signal.org/a"
            }
            let denied = mode & (index == 1 ? 8 : 64) != 0
            return WebResponse(status: status, headers: headers, body: page, url: url,
                remoteAddresses: denied ? ["93.184.216.34","127.0.0.1"] : ["93.184.216.34"])
        }
        func run() async throws -> Bool {
            let mode = mode
            let guardTransport = PublicDestinationTransport(self) { host in
                let refuse = mode & (host == "www.signal.org" ? 4 : 32) != 0
                return refuse ? ["93.184.216.34","10.0.0.1"] : ["93.184.216.34"]
            }
            let fetcher = LinkPreviewPageFetcher(transport: guardTransport, parser: LinkPreviewParser())
            let scheme = mode & 1 == 0 ? "https" : "http"
            let port = mode & 2 == 0 ? "" : ":8443"
            let result = try await fetcher.page("\(scheme)://www.signal.org\(port)/a")
            return result?.title == "Example title"
        }
    }

    @Test func previewRoute() async throws {
        let hops = try replay((0..<256).map { "hop \($0)" })
        for n in 0..<256 {
            let web = Pages(n)
            let result = try await web.run()
            try #require(String(result) == hops[n], "route \(n)")
            let requests = web.calls.withLock { $0 }
            let expected = n & 7 != 0 ? 0 : n & 56 != 0 ? 1 : 2
            try #require(requests.count == expected, "route \(n)")
        }
        for limit in [1,19,20,21] {
            let web = Pages(0, length: limit)
            let result = try await web.run()
            #expect(String(result) == (try replay(["long \(limit)"]))[0])
            #expect(web.calls.withLock { $0.count } == min(limit,20))
        }
    }

    @Test func previewAssociation() throws {
        let expected = try replay((0..<8).map { "preview \($0)" })
        let (store,url) = try LinkedClient.temporaryDatabase()
        defer { try? store.pool.close(); try? FileManager.default.removeItem(at: url) }
        try store.pool.write { db in
            let peer = UUID().uuidString.lowercased()
            let chat = try MessageStore.privateConversation(db, serviceId: peer)
            for n in 0..<8 {
                var preview = Signalservice_Preview()
                preview.url = n & 1 == 0 ? "http://signal.org/a" : "https://signal.org/a"
                preview.title = "title"
                let body = n & 4 == 0 ? "https://signal.org/another" : preview.url
                let stamp = Int64(10+n)
                let id = try MessageStore.insert(db, .init(conversationId: chat, type: "incoming",
                    body: body, sentAt: UInt64(stamp), source: peer, sourceDevice: 1,
                    serverGuid: nil, serverTimestamp: UInt64(stamp), unidentified: false))
                let count = try MessageStore.storePreviews(db, messageId: id, conversationId: chat,
                    sentAt: stamp, messageType: "incoming", body: body, [preview], isStory: n & 2 != 0)
                let row = try String.fetchOne(db, sql: "SELECT json_extract(json,'$.preview[0].url') FROM messages WHERE id=?", arguments: [id])
                #expect(String(row == preview.url) == expected[n])
                #expect(count <= 1)
            }
        }
    }
}
