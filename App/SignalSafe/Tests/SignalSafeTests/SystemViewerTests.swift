// The main-actor handoff in Verification/System. Inject controlled decoder and
// writer outcomes. SystemStoreConformanceTests checks the real writer separately.
import Foundation
import GRDB
import LibSignalClient
@testable import SignalCore
import SignalUI
import Testing
@testable import SignalSafe

@MainActor @Suite struct SystemViewerTests {
    private actor Source: VideoFrameSource {
        private(set) var closed = 0
        func frames(_ count: Int) async throws -> [VideoPlanes] { [] }
        func seek(to seconds: Double) async throws {}
        func close() async { closed += 1 }
    }

    @Test func refusedVideoIsUnloaded() async throws {
        for cancel in [false, true] {
            let source = Source()
            let player = VideoPlaybackEngine(autoDrive: false)
            await player.load(source, duration: 1, rotation: 0)
            try #require(player.isLoaded)
            let session = SignalSession()
            let gate = ViewerGate()
            defer { gate.release(); session.closeViewOnce() }
            let task = session.startViewOnce(messageId: "video", decode: {
                ViewOnceViewer(messageId: "video", player: player, authorTitle: "fixture",
                               authorColor: "A200", timestamp: Date(timeIntervalSince1970: 1))
            }, consume: { () async -> Int? in
                await gate.wait()
                return cancel ? 1 : nil
            }, authorize: { _ in
                Issue.record("a refused or cancelled video reached presentation")
                return false
            })
            try await gate.entered()
            if cancel { session.closeViewOnce() }
            gate.release()
            await task?.value
            #expect(session.viewOnceViewer == nil && !player.isLoaded && !player.isPlaying)
            #expect(await source.closed == 1)
        }
    }

    @Test func quitDeadlineWhileDraining() async throws {
        let blocked = ViewerGate(), finished = ViewerGate()
        let watchdog = Task {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            Issue.record("quit waited for a non-cooperative handler")
            blocked.release()
        }
        defer { watchdog.cancel(); blocked.release(); finished.release() }
        await SignalSession.waitForQuit(timeout: .milliseconds(5)) {
            await blocked.wait()
            await finished.wait()
        }
        try await blocked.entered()
        blocked.release()
        try await finished.entered()
    }

    @Test func closeDropsViewer() {
        let session = SignalSession()
        for message in ["first", "second"] {
            let frame = RGBAImage(width: 1, height: 1, pixels: Data([1, 2, 3, 255]), scale: 1)
            session.viewOnceViewer = ViewOnceViewer(messageId: message, image: frame,
                authorTitle: "fixture", authorColor: "A200", timestamp: Date(timeIntervalSince1970: 1))
            #expect(session.viewOnceViewer?.messageId == message)
            session.closeViewOnce()
            #expect(session.viewOnceViewer == nil)
            session.closeViewOnce()
            #expect(session.viewOnceViewer == nil)
        }
    }
}

private enum ViewerOracle {
    static let path = ProcessInfo.processInfo.environment["SEREIN_SYSTEM_ORACLE"] ??
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../Verification/System/.lake/build/bin/oracle").standardized.path
    static var available: Bool { FileManager.default.isExecutableFile(atPath: path) }

    static func answers(_ traces: [String]) throws -> [String] {
        let p = Process(), input = Pipe(), output = Pipe()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = ["viewer"]
        p.standardInput = input
        p.standardOutput = output
        try p.run()
        try input.fileHandleForWriting.write(contentsOf: Data((traces.joined(separator: "\n") + "\n").utf8))
        try input.fileHandleForWriting.close()
        let bytes = try output.fileHandleForReading.readToEnd() ?? Data()
        p.waitUntilExit()
        try #require(p.terminationStatus == 0)
        let rows = String(decoding: bytes, as: UTF8.self).split(separator: "\n").map(String.init)
        try #require(rows.count == traces.count)
        return rows
    }
}

@MainActor private final class ViewerGate {
    private var held: CheckedContinuation<Void, Never>?
    private var released = false
    enum Failure: Error { case timeout, rollback }

    func wait() async {
        if released { return }
        await withCheckedContinuation { held = $0 }
    }

    func entered() async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while held == nil {
            if ContinuousClock.now >= deadline { throw Failure.timeout }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    func release() {
        released = true
        held?.resume()
        held = nil
    }
}

extension SystemViewerTests {
    @Test func committedGrantToViewer() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("viewer-\(UUID()).sqlite")
        let db = try SignalDatabase(url: url, key: SignalCrypto.randomBytes(32))
        let session = SignalSession()
        defer {
            session.closeViewOnce()
            try? db.pool.close()
            for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
        }
        let account = Account(aci: UUID().uuidString.lowercased(), pni: nil, number: "+14155550100",
            deviceId: 2, password: "fixture", deviceName: "viewer", aciIdentity: .generate(), pniIdentity: nil,
            aciRegistrationId: 1, pniRegistrationId: nil, profileKey: nil, masterKey: nil,
            accountEntropyPool: nil, readReceipts: false)
        let messenger = Messenger(account: account, database: db, socket: SocketManager(
            net: Net(env: .staging, userAgent: "SignalSafe-Tests", buildVariant: .production)),
            trustRoots: [], jobs: JobQueue(database: db))
        let m = try await db.pool.write { db in
            try account.save(db)
            let peer = UUID().uuidString.lowercased()
            let chat = try MessageStore.privateConversation(db, serviceId: peer)
            let id = try MessageStore.insert(db, .init(conversationId: chat, type: "incoming", body: "",
                sentAt: 100, source: peer, sourceDevice: 1, serverGuid: nil, serverTimestamp: nil,
                unidentified: false, extra: ["isViewOnce": true]))
            var file = MessageAttachment(contentType: "image/png", size: 5)
            file.path = "file"
            file.localKey = "local"
            try MessageAttachments.upsert(db, .init(messageId: id, type: .attachment, order: 0),
                conversationId: chat, sentAt: 100, receivedAt: 100, messageType: "incoming", file)
            try MessageAttachments.updateMessageFlags(db, messageId: id)
            return try #require(try ConversationQueries.messages(db, ids: [id]).first)
        }
        let task = session.startViewOnce(messageId: m.id, database: db, decode: { self.image(m.id) },
            consume: {
                try await db.pool.write { writer in
                    try messenger.claimViewOnce(writer, id: m.id, matching: m, now: MessageStore.now())
                }
            }, authorize: { try messenger.takeViewOncePresentation($0, messageId: m.id) })
        await task?.value
        try #require(session.viewOnceViewer?.messageId == m.id)
        let observed = try #require(session.viewOnceRemovalTask)
        try await db.pool.write { try DeleteForMe.deleteMessage($0, m.id) }
        let deadline = ContinuousClock.now + .seconds(5)
        while session.viewOnceViewer != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(session.viewOnceViewer == nil)
        await observed.value
        #expect(session.viewOnceRemovalTask == nil)
    }

    private enum Schedule: String, CaseIterable {
        case success = "begin decode.1 commit.1 show.1"
        case duplicate = "begin begin decode.1 commit.1 show.1"
        case decodeFails = "begin fail.1"
        case rollback = "begin decode.1 rollback.1 show.1"
        case linkedOpen = "begin decode.1 sync commit.1 show.1"
        case expires = "begin decode.1 commit.1 advance.2000 show.1"
        case closeWhileDecoding = "begin close decode.1 commit.1 show.1"
        case closeWhileWaiting = "begin decode.1 commit.1 close show.1"
        case shutdown = "begin decode.1 commit.1 restart show.1"
        case retired = "begin decode.1 commit.1 unlink relink.1 show.1"
        case newRequest = "begin close begin decode.1 decode.2 commit.2 show.2"
    }

    private func image(_ messageId: String) -> ViewOnceViewer {
        ViewOnceViewer(messageId: messageId,
            image: RGBAImage(width: 1, height: 1, pixels: Data([1, 2, 3, 255]), scale: 1),
            authorTitle: "fixture", authorColor: "A200", timestamp: Date(timeIntervalSince1970: 1))
    }

    @Test(.enabled(if: ViewerOracle.available, "build the oracle: Tools/verify-system.sh"))
    func viewerHandoff() async throws {
        let expected = try ViewerOracle.answers(Schedule.allCases.map(\.rawValue))
        for (i, schedule) in Schedule.allCases.enumerated() {
            let session = SignalSession()
            let decode = ViewerGate(), writer = ViewerGate(), replacement = ViewerGate()
            defer { decode.release(); writer.release(); replacement.release(); session.closeViewOnce() }
            var calls = 0, grants = 0
            let started = session.startViewOnce(messageId: "m", decode: {
                await decode.wait()
                return schedule == .decodeFails ? nil : self.image("m")
            }, consume: { () async throws -> Int? in
                calls += 1
                await writer.wait()
                if schedule == .rollback { throw ViewerGate.Failure.rollback }
                return schedule == .linkedOpen ? nil : 1
            }, authorize: { grant in
                guard schedule != .expires, grant == 1 else { return false }
                grants += 1
                return true
            })
            let task = try #require(started)
            try await decode.entered()
            #expect(session.viewOnceViewer == nil)
            if schedule == .duplicate {
                let other = session.startViewOnce(messageId: "other", decode: { self.image("other") },
                    consume: { 2 }, authorize: { _ in true })
                #expect(other == nil)
            }
            if schedule == .closeWhileDecoding || schedule == .newRequest { session.closeViewOnce() }
            if schedule == .newRequest {
                let second = session.startViewOnce(messageId: "next", decode: {
                    await replacement.wait()
                    return self.image("next")
                }, consume: { 2 }, authorize: { _ in grants += 1; return true })
                let next = try #require(second)
                try await replacement.entered()
                decode.release()
                writer.release()
                await task.value
                #expect(session.viewOnceViewer == nil && session.viewOnceOpening != nil)
                replacement.release()
                await next.value
                #expect(session.viewOnceViewer?.messageId == "next")
            } else {
                decode.release()
                switch schedule {
                case .decodeFails, .closeWhileDecoding: break
                default:
                    try await writer.entered()
                    #expect(session.viewOnceViewer == nil)
                    if schedule == .closeWhileWaiting { session.closeViewOnce() }
                    if schedule == .retired { session.wasUnlinked() }
                    if schedule == .shutdown { await session.shutdownClient(timeout: .seconds(1)) }
                }
                writer.release()
                await task.value
            }
            let noWriter = schedule == .decodeFails || schedule == .closeWhileDecoding || schedule == .newRequest
            #expect(calls == (noWriter ? 0 : 1))
            #expect(session.viewOnceOpening == nil)
            let actual = "\(session.viewOnceViewer == nil ? 0 : 1) \(grants)"
            #expect(actual == expected[i], "disagree \(schedule.rawValue): model \(expected[i]) | Swift \(actual)")
        }
    }
}
