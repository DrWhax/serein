import Foundation
import Synchronization
@testable import SignalRingRTC
import Testing
@testable import SwiftCallingServiceAdapter

@Suite(.serialized, .enabled(if: CallBoundaryOracle.available, "build the oracle: Tools/verify-callboundary.sh"))
struct GroupHTTPConformanceTests {
    private func start(_ http: GroupHTTP, room: Int64) async throws -> (JSONValue, Task<GroupHTTP.Reply, Never>) {
        let (events, writer) = AsyncStream<JSONValue>.makeStream()
        let job = Task {
            defer { writer.finish() }
            return await http.perform(.object(["room": .int(room)])) { _ = writer.yield($0) }
        }
        var reader = events.makeAsyncIterator()
        let event = try #require(await reader.next())
        #expect(event["room"] == .int(room))
        let id = event["requestId"]
        try #require((id.uint64 ?? 0) >= 0x8000_0000)
        return (id, job)
    }

    private func reply(_ http: GroupHTTP, _ id: JSONValue, _ status: Int64, _ body: Data) {
        #expect(http.complete("receivedHttpResponse", ["requestId": id, "statusCode": .int(status), "body": .bytes(body)]))
    }

    @MainActor @Test func callbackOrigins() async throws {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: CallBoundaryOracle.path)
        process.arguments = ["origins"]
        process.standardOutput = output
        try process.run()
        let rows = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n")
        process.waitUntilExit()
        try #require(process.terminationStatus == 0 && rows.count == 128)
        let request: JSONValue = .object(["type":.string("sendHttpRequest"), "requestId":.int(0x8000_0001)])
        for n in rows.indices {
            let first = FakeEndpoint(), replacement = FakeEndpoint()
            let endpoints = Mutex([first,replacement])
            let rtc = try RingRTC(endpoint: { _ in endpoints.withLock { $0.removeFirst() } })
            var pending: RingRTC.HTTPReply?
            rtc.handleSendHttpRequest = { [weak rtc] id,_,_,_,_ in pending = rtc?.httpReply(requestId: id) }
            rtc.process([request],generation: 0)
            let old = try #require(pending)
            pending = nil
            if n & 1 != 0 { try rtc.setConfig(fieldTrials: [:]) }
            let current = n & 1 != 0 ? replacement : first
            if n & 2 != 0 {
                current.gen.store(1, ordering: .relaxed)
                rtc.process([request],generation: 0)
                #expect(pending == nil)
            }
            if n & 4 != 0 { current.live.store(false, ordering: .relaxed) }
            let before = current.sent.count
            if n & 8 == 0 { old.received(status: 200,body: Data([7])) }
            else { old.failed("cancelled") }
            let completed = current.sent.count
            old.failed("duplicate")
            let twice = current.sent.count != completed
            if first !== current { #expect(first.sent.isEmpty) }
            // A new request may have the same numeric id in the next endpoint.
            current.live.store(true, ordering: .relaxed)
            rtc.process([request],generation: current.generation)
            let fresh = try #require(pending)
            fresh.received(status: 201,body: Data([9]))
            #expect(current.sent.count == completed + 1 && current.sent.last == "receivedHttpResponse")

            let room = GroupRoom(id: 1, group: Data([1]), fields: [:], link: false, http: GroupHTTP(),
                                 devices: { fatalError("room fixture does not use media") }, emit: { _ in })
            let version = await room.version
            if n & 8 != 0 { await room.leave() }
            if n & 16 != 0 { await room.close() }
            let poll: UInt64? = n & 32 != 0 ? UInt64((n >> 6) & 1) : nil
            let accepted = await room.acceptsCompletion(version: version, poll: poll)
            try #require("\(completed != before) \(twice) \(accepted)" == String(rows[n]), "callback \(n)")
            await room.close()
        }
    }

    @Test func pollIDExhaustion() async throws {
        let endpoint = GroupHTTP(lastIssued: .max - 2)
        defer { endpoint.close() }
        let (lastButOne, a) = try await start(endpoint, room: 1)
        let (last, b) = try await start(endpoint, room: 2)
        #expect(lastButOne.uint64 == 0xffff_fffe && last.uint64 == 0xffff_ffff)
        a.cancel()
        #expect(await a.value.status == 602)
        reply(endpoint, lastButOne, 201, Data())
        let refused = await endpoint.perform(.object([:])) { _ in Issue.record("request id reused") }
        #expect(refused.status == 602)
        reply(endpoint, last, 202, Data([2]))
        #expect(await b.value.status == 202)
    }

    @Test func roomPollLifecycle() async throws {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: CallBoundaryOracle.path)
        process.arguments = ["poll"]
        process.standardOutput = output
        try process.run()
        let rows = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n")
        process.waitUntilExit()
        try #require(process.terminationStatus == 0 && rows.count == 6)
        for n in rows.indices {
            let http = GroupHTTP()
            defer { http.close() }
            let (a, first) = try await start(http, room: 1)
            let (b, second) = try await start(http, room: 2)
            let distinct = a != b
            try #require(distinct)
            #expect(!http.complete("receivedHttpResponse", ["requestId": .int(1)]))
            switch n {
            case 0,1: reply(http, a, 200, Data(repeating: 5, count: (1 << 20) + n))
            case 2: #expect(http.complete("httpRequestFailed", ["requestId": a]))
            case 3: first.cancel()
            case 4: http.close()
            default: break // Exercise the production timeout.
            }
            // Complete the other room before waiting for the first timeout.
            reply(http, b, 203, Data([7]))
            let one = await first.value
            reply(http, a, 401, Data([1]))
            let two = await second.value
            #expect(one.body == (n == 0 ? Data(repeating: 5, count: 1 << 20) : Data()))
            #expect(two.body == (n == 4 ? Data() : Data([7])))
            http.close()
            let closed = await http.perform(.object([:])) { _ in Issue.record("issued on closed endpoint") }
            let observed = "\(one.status) \(two.status) \(distinct) \(closed.status != 602)"
            #expect(observed == String(rows[n]))
        }
    }

    @Test func pollCapacity() async throws {
        let http = GroupHTTP()
        defer { http.close() }
        var live: [(JSONValue,Task<GroupHTTP.Reply,Never>)] = []
        for i in 0..<64 { live.append(try await start(http, room: Int64(i))) }
        let overflow = await http.perform(.object([:])) { _ in Issue.record("over capacity") }
        #expect(overflow.status == 602)
        let (old, job) = live.removeFirst()
        job.cancel()
        #expect(await job.value.status == 602)
        let (next, waiting) = try await start(http, room: 64)
        #expect(next != old)
        reply(http, old, 201, Data())
        reply(http, next, 202, Data())
        #expect(await waiting.value.status == 202)
        http.close()
        for (_, pending) in live { #expect(await pending.value.status == 602) }
    }
}
