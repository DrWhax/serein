// Verification/CallBoundary/CallBoundary/Session.lean. Observe only key
// transitions and permissions. Never write media keys to the test log.
import Foundation
import Testing
@testable import SwiftCalling

@Suite(.enabled(if: CallBoundaryOracle.available, "build the oracle: Tools/verify-callboundary.sh"))
struct CallSessionConformanceTests {
    private func traces(_ mode: String) throws -> [String] {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: CallBoundaryOracle.path)
        p.arguments = [mode]
        p.standardOutput = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        try #require(p.terminationStatus == 0)
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    @Test func captureConsent() throws {
        let answers = try traces("controls")
        try #require(answers.count == 256)
        for i in answers.indices {
            let g = GroupMediaSession.Permission(admitted: i & 1 != 0, peers: i & 2 != 0, connected: i & 4 != 0,
                ended: i & 8 != 0, live: i & 16 != 0, audio: i & 32 != 0, video: i & 64 != 0, presenting: i & 128 != 0)
            #expect("\(g.audio) \(g.camera) \(g.screen)" == answers[i], "controls \(i)")
        }
    }

    @Test func rotationSchedules() throws {
        let alice = UUID(), bob = UUID()
        let runs = try traces("keys")
        try #require(runs.count == 64)
        var rotations = 0, overlapping = 0
        for line in runs {
            var crypto = GroupFrameCrypto(), now = ContinuousClock.now
            var generation = 0
            let events = line.split(separator: " ")
            try #require(events.count == 32)
            for (index, event) in events.enumerated() {
                let parts = event.split(separator: ".")
                try #require(parts.count == 5)
                let mask = try #require(Int(parts[0]))
                let elapsed = try #require(Int(parts[1]))
                now += .milliseconds(elapsed)
                if index == 16 {
                    let oldKey = crypto.sendingKey.secret
                    crypto = GroupFrameCrypto()
                    generation = 0
                    let distinct = crypto.sendingKey.secret != oldKey
                    #expect(distinct && crypto.pendingKey == nil)
                }
                let pending = crypto.pendingKey?.secret
                let following = crypto.applyRotation(at: now)
                if let pending, crypto.sendingKey.secret == pending {
                    generation += 1
                    rotations += 1
                    if following != nil { overlapping += 1 }
                }
                var roster: [UInt32: UUID] = [:]
                if mask & 1 != 0 { roster[16] = alice }
                if mask & 2 != 0 { roster[32] = alice }
                if mask & 4 != 0 { roster[48] = bob }
                try crypto.reconcileMembers(roster, at: now)
                let observed = "\(generation).\(crypto.sendingKey.ratchet).\(crypto.pendingKey != nil)"
                try #require(observed == parts.dropFirst(2).joined(separator: "."), "transition \(index): \(event)")
            }
        }
        #expect(rotations > 0 && overlapping > 0)
    }

    @Test func replacementRevokesReceiver() throws {
        let now = ContinuousClock.now, alice = UUID(), bob = UUID()
        let receiver = GroupFrameCrypto(), sender = GroupFrameCrypto()
        try receiver.reconcileMembers([16: alice, 32: alice], at: now)
        try receiver.install(secret: sender.sendingKey.secret, ratchet: 0, demuxID: 16, sender: alice)
        try receiver.reconcileMembers([32: alice], at: now)
        #expect(receiver.pendingKey != nil)
        try receiver.reconcileMembers([16: bob, 32: alice], at: now)
        let frame = try sender.seal(Data([1, 2]))
        #expect(throws: GroupFrameCrypto.Failure.unknownSender) { try receiver.open(frame, from: 16) }
        #expect(throws: GroupFrameCrypto.Failure.unknownSender) {
            try receiver.install(secret: sender.sendingKey.secret, ratchet: 0, demuxID: 16, sender: alice)
        }
        #expect(receiver.applyRotation(at: now + .milliseconds(4999)) == nil)
        #expect(receiver.pendingKey != nil)
        _ = receiver.applyRotation(at: now + .seconds(5))
        #expect(receiver.pendingKey == nil)
    }
}
