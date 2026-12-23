import Foundation
import SignalRingRTC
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
