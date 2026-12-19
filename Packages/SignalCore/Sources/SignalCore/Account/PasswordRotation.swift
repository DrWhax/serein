// The device password's weekly change (ts/services/passwordRotation.preload.ts,
// AccountManager.rotatePassword and background.preload.ts's onAuthSuccess / onUnlinkRequested).
//
// Both passwords are stored before the server is asked: a change closes the connection, so its
// answer may be lost although it took effect. The new one is tried first; once the server
// accepts it the old one goes (`fallbackPassword`), and when the server refuses it the old one
// is used again. Stricter than upstream: a refused new password is kept aside until the next
// change, and tried if the old one is refused later, so a change the server applies late
// cannot lock this device out.

import Foundation
import GRDB
import LibSignalClient

public enum PasswordRotationError: Error, Equatable {
    case notLinked
    /// The last change's outcome is not known yet.
    case unfinished
}

/// The stored passwords: `password`, and `fallbackPassword` while a change is unconfirmed.
public struct DevicePasswords: Sendable {
    static let refusedKey = "serein_refusedPassword"
    let database: SignalDatabase

    public init(database: SignalDatabase) { self.database = database }

    /// `generatePassword`: 32 characters, the least a change accepts.
    static func generate() -> String { SignalCrypto.randomBytes(24).base64EncodedString() }

    /// A new password takes the place of the current one, which becomes the fallback.
    func begin() async throws -> String {
        let new = Self.generate()
        try await database.pool.write { db in
            guard let old = try Items.get(db, "password", as: String.self) else { throw PasswordRotationError.notLinked }
            guard try Items.get(db, "fallbackPassword", as: String.self) == nil else { throw PasswordRotationError.unfinished }
            try Items.set(db, "fallbackPassword", old)
            try Items.set(db, "password", new)
            try Items.remove(db, Self.refusedKey)
        }
        return new
    }

    /// The change never reached the server: the old password stays.
    func cancel(_ new: String) async throws {
        try await database.pool.write { db in
            guard try Items.get(db, "password", as: String.self) == new,
                  let old = try Items.get(db, "fallbackPassword", as: String.self) else { return }
            try Items.set(db, "password", old)
            try Items.remove(db, "fallbackPassword")
        }
    }

    /// The server accepted `used`. If it is the current password, a pending change is done.
    func accepted(_ used: String, now: Int64 = MessageStore.now()) async throws {
        try await database.pool.write { db in
            guard try Items.get(db, "password", as: String.self) == used,
                  try Items.get(db, "fallbackPassword", as: String.self) != nil else { return }
            try Items.remove(db, "fallbackPassword")
            try Items.set(db, PasswordRotation.changedAtKey, now)
        }
    }

    /// The server refused `used`: the password to try instead, or nil when there is none.
    func refused(_ used: String) async throws -> String? {
        try await database.pool.write { db in
            guard let current = try Items.get(db, "password", as: String.self) else { return nil }
            if current != used { return current }
            let fallback = try Items.get(db, "fallbackPassword", as: String.self)
            guard let next = try fallback ?? Items.get(db, Self.refusedKey, as: String.self) else { return nil }
            try Items.set(db, "password", next)
            try Items.set(db, Self.refusedKey, current)
            try Items.remove(db, "fallbackPassword")
            return next
        }
    }
}

public struct PasswordRotation: Sendable {
    static let changedAtKey = "passwordChangedAt"
    static let interval: Int64 = 7 * 24 * 3600 * 1000
    let database: SignalDatabase
    let socket: SocketManager

    public init(database: SignalDatabase, socket: SocketManager) {
        self.database = database
        self.socket = socket
    }

    /// CheckScheduler: a week after the last change (±5%), the first one spread over a week so
    /// that not every device changes at once. While the server's flag is off nothing is changed,
    /// and the next check is a week later, as upstream.
    @discardableResult
    func runIfDue(now: Int64 = MessageStore.now()) async throws -> Bool {
        let due = try await database.pool.write { db -> Bool in
            let jitter = Int64(Double(Self.interval) * Double.random(in: -0.05...0.05))
            guard let last = try Items.get(db, Self.changedAtKey, as: Int64.self) else {
                try Items.set(db, Self.changedAtKey, now - Int64.random(in: 0..<Self.interval))
                return false
            }
            // A clock that was ahead when the time was saved does not put the change off for good.
            guard last > now || now - last >= Self.interval + jitter else { return false }
            guard try RemoteConfig.isFeatureEnabled(db, prodKey: "desktop.rotateDevicePassword.prod", version: SignalClient.desktopVersion) else {
                try Items.set(db, Self.changedAtKey, now)
                return false
            }
            return true
        }
        guard due else { return false }
        try await rotate()
        return true
    }

    /// `rotatePassword`
    func rotate() async throws {
        guard await socket.isConnected else { throw ChatRequestError.notConnected }
        let passwords = DevicePasswords(database: database)
        let new = try await passwords.begin()
        var failure: (any Error)?
        do {
            try await socket.changeDevicePassword(to: new)
        } catch {
            if SocketManager.needsHTTP2(error) {
                try await passwords.cancel(new)
                throw error
            }
            failure = error
        }
        // Re-authenticate either way: whether the server knows the new password settles it.
        await socket.changePassword(to: new)
        if let failure { throw failure }
    }
}
