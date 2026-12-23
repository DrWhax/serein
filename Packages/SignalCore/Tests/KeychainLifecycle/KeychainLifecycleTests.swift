// Standalone signed QA process. No production service names or database paths.
import Foundation
import SignalCore
import Security

enum Failure: Error { case inconsistent }

func exists(_ store: KeychainDatabaseKeyStore) throws -> Bool {
    let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: store.service,
                                  kSecAttrAccount: store.account, kSecMatchLimit: kSecMatchLimitOne]
    let status = SecItemCopyMatching(query as CFDictionary, nil)
    guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError.status(status) }
    return status == errSecSuccess
}
func check(_ ok: Bool) throws {
    guard ok else { throw Failure.inconsistent }
}

func exercise() throws {
    let service = "org.serein.qa.\(UUID().uuidString)"
    let first = KeychainDatabaseKeyStore(service: service, account: "first")
    let second = KeychainDatabaseKeyStore(service: service, account: "second")
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(service)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    defer { try? first.deleteKey(); try? second.deleteKey() }
    let original = try first.loadOrCreateKey()
    let other = try second.loadOrCreateKey()
    try check(original.count == 32 && other.count == 32 && original != other)
    let file = root.appendingPathComponent("store.sqlite")
    let database = try SignalDatabase(url: file, keyStore: first)
    try database.pool.close()
    let reopened = try SignalDatabase(url: file, keyStore: first)
    try reopened.pool.close()
    try check(try first.loadOrCreateKey() == original)
    try first.deleteKey()
    try first.deleteKey()
    let missing = try !exists(first)
    try check(missing)
    let replacement = try first.loadOrCreateKey()
    try check(replacement.count == 32 && replacement != original)
    try check(try second.loadOrCreateKey() == other)
    let old = try? SignalDatabase(url: file, keyStore: first)
    try old?.pool.close()
    try check(old == nil)
    let new = try SignalDatabase(url: root.appendingPathComponent("replacement.sqlite"), keyStore: first)
    try new.pool.close()
    try first.deleteKey()
    try second.deleteKey()
    let cleared = try !exists(first) && !exists(second)
    try check(cleared)
    print("\(original != other) \(missing) \(replacement != original) \(old == nil) \(cleared)")
}

@main struct KeychainLifecycleTests {
    static func main() throws { try exercise() }
}
