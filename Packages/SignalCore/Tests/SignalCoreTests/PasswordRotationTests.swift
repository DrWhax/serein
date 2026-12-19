// The device password's change: the server's answer may be lost and the app may quit at any
// point, and the device still ends up with a password the server accepts.

import Foundation
import GRDB
import LibSignalClient
import Testing
@testable import SignalCore

@Suite(.serialized) struct PasswordRotationTests {
    struct Stored: Equatable { var password: String?; var fallback: String?; var refused: String? }

    static func stored(_ database: SignalDatabase) async throws -> Stored {
        try await database.pool.read { db in
            Stored(password: try Items.get(db, "password"), fallback: try Items.get(db, "fallbackPassword"),
                   refused: try Items.get(db, DevicePasswords.refusedKey))
        }
    }

    static func waitUntil(_ what: String, _ check: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            if try await check() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw HarnessError(description: "timed out waiting for \(what)")
    }

    @Test func storedPasswordsFollowTheServer() async throws {
        let (database, url) = try LinkedClient.temporaryDatabase()
        defer { try? FileManager.default.removeItem(at: url) }
        let passwords = DevicePasswords(database: database)
        await #expect(throws: PasswordRotationError.notLinked) { _ = try await passwords.begin() }
        try await database.pool.write { try Items.set($0, "password", "old") }
        #expect(try await passwords.refused("old") == nil)      // nothing else to try

        let new = try await passwords.begin()
        #expect(new.utf8.count == 32)                           // the least libsignal takes
        #expect(try await Self.stored(database) == Stored(password: new, fallback: "old"))
        await #expect(throws: PasswordRotationError.unfinished) { _ = try await passwords.begin() }
        // A connection still opened with the old one settles nothing.
        try await passwords.accepted("old")
        #expect(try await passwords.refused("old") == new)
        #expect(try await Self.stored(database) == Stored(password: new, fallback: "old"))
        // Refused: the old one again, the new one kept aside in case the change comes late.
        #expect(try await passwords.refused(new) == "old")
        #expect(try await Self.stored(database) == Stored(password: "old", refused: new))
        try await passwords.accepted("old")
        #expect(try await Self.stored(database) == Stored(password: "old", refused: new))
        #expect(try await passwords.refused("old") == new)
        #expect(try await passwords.refused(new) == "old")

        let next = try await passwords.begin()
        #expect(try await Self.stored(database) == Stored(password: next, fallback: "old"))
        try await passwords.accepted(next, now: 5)
        #expect(try await Self.stored(database) == Stored(password: next))
        #expect(try await database.pool.read { try Items.get($0, "passwordChangedAt", as: Int64.self) } == 5)

        // Never sent: as if it had not begun.
        let unsent = try await passwords.begin()
        try await passwords.cancel(unsent)
        #expect(try await Self.stored(database) == Stored(password: next))
    }

    @Test func changesThePasswordOnTheServer() async throws {
        try await LinkedClient.with { c in
            let old = c.account.password
            // The server closes the connection, so the call itself may fail; the outcome counts.
            try? await PasswordRotation(database: c.database, socket: c.socket).rotate()
            try await Self.waitUntil("the new password") {
                let s = try await Self.stored(c.database)
                return s.password != old && s.fallback == nil && s.refused == nil
            }
            let new = try #require(try await Self.stored(c.database).password)
            _ = try await c.socket.authenticatedRequest("GET", "/v2/config")
            // The server knows the new one only.
            let other = SocketManager(net: c.net, credentials: ChatCredentials(username: c.account.credentials.username, password: old))
            await #expect(throws: (any Error).self) { try await other.connect(listener: c.receiver) }
            await other.disconnect()
            #expect(try await c.database.pool.read { try Account.load($0)?.password } == new)
        }
    }

    /// The change was stored here and never reached the server (the app quit in between).
    @Test func fallsBackWhenTheServerNeverChanged() async throws {
        try await LinkedClient.with { c in
            let old = c.account.password
            await c.socket.disconnect()
            let new = try await DevicePasswords(database: c.database).begin()
            await c.socket.setCredentials(try #require(try await c.database.pool.read { try Account.load($0) }).credentials)
            try await c.socket.connect(listener: c.receiver)
            #expect(await c.socket.isConnected)
            #expect(try await Self.stored(c.database) == Stored(password: old, refused: new))

            // The server applies it after all: the next connection finds its way to the new one.
            _ = try await c.server.call("setDesktopPassword", ["password": new])
            try await Self.waitUntil("the late password") {
                guard await c.socket.isConnected else { return false }
                return try await Self.stored(c.database).password == new
            }
            _ = try await c.socket.authenticatedRequest("GET", "/v2/config")
        }
    }

    @Test func changesWeeklyWhenTheServerSaysSo() async throws {
        try await LinkedClient.with { c in
            let rotation = PasswordRotation(database: c.database, socket: c.socket)
            let week = PasswordRotation.interval, old = c.account.password
            let linked = try #require(try await c.database.pool.read { try Items.get($0, "passwordChangedAt", as: Int64.self) })
            #expect(try await rotation.runIfDue(now: linked + week / 2) == false)
            // Due, but the flag is off: looked at again a week later.
            #expect(try await rotation.runIfDue(now: linked + 2 * week) == false)
            #expect(try await c.database.pool.read { try Items.get($0, "passwordChangedAt", as: Int64.self) } == linked + 2 * week)
            #expect(try await Self.stored(c.database) == Stored(password: old))

            _ = try await c.server.call("setRemoteConfig", ["values": ["desktop.rotateDevicePassword.prod": "8.39.0"]])
            #expect(try await RemoteConfig.refresh(socket: c.socket, db: c.database.pool).contains("desktop.rotateDevicePassword.prod"))
            _ = try? await rotation.runIfDue(now: linked + 4 * week)
            try await Self.waitUntil("the new password") {
                let s = try await Self.stored(c.database)
                return s.password != old && s.fallback == nil
            }
        }
    }

    @Test func libsignalGetsItsOwnValues() async throws {
        try await LinkedClient.with { c in
            _ = try await c.server.call("setRemoteConfig", ["values": ["desktop.libsignalNet.grpc.MessagesSendMessage": "true", "desktop.profilesV2.prod": "8.39.0",
                                                                       "desktop.libsignalNet.expireRsaRoot.chat": "false"]])
            try await RemoteConfig.refresh(socket: c.socket, db: c.database.pool)
            #expect(try await c.database.pool.read { try RemoteConfig.libsignalValues($0) } == ["grpc.MessagesSendMessage": "true"])
            try await RemoteConfig.applyToLibsignal(c.net, db: c.database.pool)
        }
    }

    @Test func onlyTheMissingHTTP2IsRecognised() {
        #expect(SocketManager.needsHTTP2(SignalError.internalError("unexpected panic: requires an H2 connection")))
        #expect(!SocketManager.needsHTTP2(SignalError.internalError("unexpected panic: listener was not set")))
        #expect(!SocketManager.needsHTTP2(SignalError.connectionFailed("requires an H2 connection")))
    }
}
