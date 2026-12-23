// The client as the app runs it (upstream background.preload.ts start-up): the encrypted
// database (key in the Keychain), the chat sockets for an environment, linking as a new
// device or the stored account, then every service wired together and the receive loop.
// The media decoder is injected (the app's XPC client; tests pass the in-process one).

import Foundation
import MessageParsing
import Synchronization
import GRDB
import LibSignalClient
import MediaXPCInterface

/// Follow-up work belongs to a single account session. Register the task
/// before releasing the lock so retirement cannot miss an admitted task.
final class SessionWork: Sendable {
    private struct State: Sendable {
        var closed = false
        var tasks: [UUID: Task<Void, Never>] = [:]
    }
    private let state = Mutex(State())

    @discardableResult
    func start(priority: TaskPriority? = nil, _ operation: @escaping @Sendable () async -> Void) -> Bool {
        state.withLock { state in
            guard !state.closed else { return false }
            let id = UUID()
            state.tasks[id] = Task.detached(priority: priority) { [self] in
                defer { self.state.withLock { $0.tasks[id] = nil } }
                await operation()
            }
            return true
        }
    }

    var closed: Bool { state.withLock { $0.closed } }

    func stopAndWait() async {
        let pending = state.withLock { state in
            state.closed = true
            return Array(state.tasks.values)
        }
        for task in pending { task.cancel() }
        for task in pending { await task.value }
    }
}
public import SignalRingRTC

public actor SignalClient {
    /// Where the client talks to.
    public struct Config: Sendable {
        public var net: Net
        public var endpoints: ServiceEndpoints
        public var trustRoots: [PublicKey]
        public var serverPublicParams: Data
        public var genericServerPublicParams: Data
        /// Backup credentials' (the paid media tier); nil: no media tier.
        public var backupServerPublicParams: Data?
        public init(net: Net, endpoints: ServiceEndpoints, trustRoots: [PublicKey], serverPublicParams: Data, genericServerPublicParams: Data,
                    backupServerPublicParams: Data? = nil) {
            self.net = net
            self.endpoints = endpoints
            self.trustRoots = trustRoots
            self.serverPublicParams = serverPublicParams
            self.genericServerPublicParams = genericServerPublicParams
            self.backupServerPublicParams = backupServerPublicParams
        }

        public static func signal(_ env: SignalEnvironment, userAgent: String) throws -> Config {
            Config(net: env.net(userAgent: userAgent), endpoints: env.endpoints, trustRoots: try env.serverTrustRoots(),
                   serverPublicParams: env.serverPublicParams, genericServerPublicParams: env.genericServerPublicParams,
                   backupServerPublicParams: env.backupServerPublicParams)
        }
    }

    public nonisolated let config: Config
    public nonisolated let database: SignalDatabase
    public let directory: URL
    let net: Net
    public nonisolated let socket: SocketManager
    let media: any MediaProcessing
    /// Decrypted messages, contact-sync records and sticker manifests (SignalMessageParser.xpc in the app).
    let parser: any StructuredMessageParser
    let endpoints: ServiceEndpoints
    let trustRoots: [PublicKey]
    public private(set) var session: Session?

    /// Everything that needs an account.
    public struct Session: Sendable {
        public let account: Account
        public let jobs: JobQueue
        /// Dedicated queue for bulk sticker pack downloads / operations so they never head-of-line
        /// block outgoing messages, receipts or storage sync.
        public let stickerJobs: JobQueue
        public let messenger: Messenger
        public let receiver: MessageReceiver
        public let profiles: ProfileService
        public let storage: StorageService
        public let groups: GroupsService
        public let stickers: StickerService
        public let downloads: AttachmentDownloadManager
        public let attachmentStore: AttachmentStore
        public let http: HTTPClient
        /// Find by phone number (CDSI) and by username.
        public let discovery: ContactDiscovery
        public let usernames: UsernameService
        /// Our own profile (PUT /v1/profile) and the phone number privacy settings.
        public let profileWriter: ProfileWriter
        /// Refill and rotation of the pre-keys the server hands out for us.
        public let preKeys: PreKeyMaintenance
        /// Expiring messages and pins, the weekly key-transparency self check.
        public let maintenance: Maintenance
        /// Key transparency checks of a contact (the safety-number screen's "verify automatically").
        public let keyTransparency: KeyTransparencyService
        let followUps: SessionWork
    }

    /// The Signal-Desktop version this port presents (its user agent; version-gated remote config).
    public static let desktopVersion = "8.39.1"

    private var preKeyTask: Task<Void, Never>?
    private var capabilitiesTask: Task<Void, Never>?
    private var remoteConfigTask: Task<Void, Never>?
    /// The server refused this device while a session was being started: acted on after that.
    private var isStarting = false, unlinkPending = false
    private var unlinkTask: Task<Void, Never>?
    private var onUnlinked: (@Sendable () -> Void)?
    private var onUnlinking: (@Sendable (Messenger) -> Void)?

    public init(config: Config, directory: URL, keyStore: any DatabaseKeyStore = KeychainDatabaseKeyStore(), media: any MediaProcessing,
                parser: any StructuredMessageParser) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.config = config
        self.directory = directory
        database = try SignalDatabase(url: directory.appendingPathComponent("db.sqlite"), key: try keyStore.loadOrCreateKey())
        net = config.net
        socket = SocketManager(net: net, passwords: DevicePasswords(database: database))
        self.media = media
        self.parser = parser
        endpoints = config.endpoints
        trustRoots = config.trustRoots
    }

    /// The calling service for the linked account (CallingClass): ringrtc with our signalling,
    /// SFU requests, relays and group credentials. Created on the main actor (RingRTC's
    /// callbacks and the call UI live there).
    public func makeCallingService(sfuURL: URL? = nil, fieldTrials: [String: String] = [:], endpoint: @escaping RingRTCEndpointFactory) async throws -> CallingService? {
        guard let s = session else { return nil }
        guard let sfuURL = sfuURL ?? endpoints.sfuURL else { throw CallingError.missingSFUURL }
        let database = database, socket = socket
        return try await MainActor.run {
            try CallingService(account: s.account, database: database, socket: socket, http: s.http, messenger: s.messenger, groups: s.groups.api,
                               credentials: s.groups.api.credentials, config: CallingConfig(sfuURL: sfuURL), fieldTrials: fieldTrials, endpoint: endpoint)
        }
    }

    /// The stored account, if this device is linked.
    public func storedAccount() async throws -> Account? { try await database.pool.read { try Account.load($0) } }

    /// Links as a new device: `onURL` gets the `sgnl://linkdevice` URL to show as a QR code.
    /// The device offers link and sync (`backup5`): when the primary sends history, it is
    /// imported before the session starts, `onSync` reporting how far it is and `control`
    /// taking the user's cancel or retry. Throws `LinkAndSyncError.canceled` or
    /// `.relinkRequested` when the device is to be unlinked (and its data deleted).
    public func link(deviceName: String, onURL: @escaping @Sendable (String) -> Void,
                     onScanned: @escaping @Sendable () -> Void = {},
                     onSync: @escaping @Sendable (LinkAndSyncProgress) -> Void = { _ in },
                     control: LinkAndSyncControl = LinkAndSyncControl()) async throws -> Account {
        await finishUnlinking()     // what the last link left is cleared first
        await watchForUnlink()
        let linker = DeviceLinker(net: net, socket: socket, database: database)
        let account = try await linker.link(LinkOptions(deviceName: deviceName), onURL: onURL, onScanned: onScanned)
        guard try await hasLinkAndSync() else {
            try await start(account, uploadOneTimeKeys: linker)
            return account
        }
        // As upstream: the keys go up at link time, the history comes down before the session.
        try await socket.connect(listener: HoldingListener())
        try await linker.uploadOneTimePreKeys(for: account)
        try await linkAndSync(account, control: control, progress: onSync)
        try await start(account, uploadOneTimeKeys: nil)
        return account
    }

    /// Ends the session's background work (job queue, pre-key and maintenance timers) and
    /// closes the connection. A client that is replaced by another one on the same folder
    /// must be shut down first: two of them would write to one database.
    public func shutdown() async {
        await stopWorkers()
        await socket.disconnect()
    }

    /// `deleteAllData` on a linked device: this device is unlinked on the server (`DELETE
    /// /v1/devices/{id}`, as upstream; a failure there does not keep the data), the session's work
    /// and connection stop, the database closes, and the account folder (database, attachments,
    /// everything) and the database key are deleted. The client is unusable afterwards; the app
    /// starts afresh.
    public func deleteAllData(keyStore: any DatabaseKeyStore) async {
        await finishUnlinking()
        if let account = try? await storedAccount() {
            do { _ = try await socket.authenticatedRequest("DELETE", "/v1/devices/\(account.deviceId)") } catch {
                Self.diagnose("unlink failed, deleting anyway: \(String(describing: error).prefix(120))")
            }
        }
        await shutdown()
        do { try database.pool.close() } catch { Self.diagnose("database close failed: \(error)") }
        do { try FileManager.default.removeItem(at: directory) } catch { Self.diagnose("data folder not removed: \(error)") }
        do { try keyStore.deleteKey() } catch { Self.diagnose("database key not removed: \(error)") }
    }

    /// `body` once the server refuses this device (unlinked from the phone) and what its account
    /// left has been cleared: the session has ended, the chats are still here.
    public func setOnUnlinked(_ body: @escaping @Sendable () -> Void) { onUnlinked = body }

    /// Retire the UI's handle before waiting for a worker. Completion of
    /// account cleanup is reported separately through setOnUnlinked.
    public func setOnUnlinking(_ body: @escaping @Sendable (Messenger) -> Void) { onUnlinking = body }

    /// This device was linked and is not any more.
    public func isUnlinked() async -> Bool {
        await finishUnlinking()
        return (try? await database.pool.read { try Unlinking.isUnlinked($0) }) ?? false
    }

    /// The refusal's own message may still be on its way here.
    func finishUnlinking() async {
        if await socket.isUnlinked { deviceWasRefused() }
        await unlinkTask?.value
    }

    func watchForUnlink() async {
        await socket.setOnUnlinked { [weak self] in Task { await self?.deviceWasRefused() } }
    }

    func deviceWasRefused() {
        guard !isStarting else {
            unlinkPending = true
            return
        }
        guard unlinkTask == nil else { return }
        unlinkTask = Task {
            await self.unlinkAndDisconnect()
            self.unlinkTask = nil
        }
    }

    /// `unlinkAndDisconnect`
    func unlinkAndDisconnect() async {
        // Linked again in the meantime: the refusal was about the last link.
        guard await socket.isUnlinked else { return }
        Self.diagnose("the server refuses this device: it was unlinked")
        if let session { onUnlinking?(session.messenger) }
        await stopWorkers()
        session = nil
        await socket.disconnect()
        await socket.clearCredentials()
        do { try await database.pool.write { try Unlinking.removeAllConfiguration($0) } } catch {
            Self.diagnose("unlink: the old configuration was not removed: \(String(describing: error).prefix(120))")
        }
        onUnlinked?()
    }

    /// The Mac woke or the network changed: reconnect now (SocketManager.reconnectNow).
    public func reconnectNow() async { await socket.reconnectNow() }

    /// The session's background work stops, and what it was doing finishes (the job queue's
    /// handler, a download, a pre-key check that is mid-request).
    func stopWorkers() async {
        let preKeys = preKeyTask
        preKeyTask = nil
        preKeys?.cancel()
        let capabilities = capabilitiesTask
        capabilities?.cancel()
        capabilitiesTask = nil
        let remoteConfig = remoteConfigTask
        remoteConfigTask = nil
        remoteConfig?.cancel()
        if let session {
            // A stalled worker must not delay cancellation of its siblings.
            // Relinking and deleting data still require every drain to finish.
            async let maintenance: Void = session.maintenance.stopAndWait()
            async let jobs: Void = session.jobs.stopAndWait()
            async let stickers: Void = session.stickerJobs.stopAndWait()
            async let downloads: Void = session.downloads.stopAndWait()
            async let receiver: Void = session.receiver.stopAndWait()
            async let callbacks: Void = session.followUps.stopAndWait()
            _ = await (maintenance, jobs, stickers, downloads, receiver, callbacks)
        }
        await preKeys?.value
        await capabilities?.value
        await remoteConfig?.value
    }

    /// Starts the stored account's session. A link and sync the app quit during goes on first
    /// (as `link`'s: `onSync`, `control`, the same errors).
    @discardableResult
    public func resume(onSync: @escaping @Sendable (LinkAndSyncProgress) -> Void = { _ in },
                       control: LinkAndSyncControl = LinkAndSyncControl()) async throws -> Session? {
        guard let account = try await storedAccount() else { return nil }
        await socket.setCredentials(account.credentials)
        await watchForUnlink()
        try? await RemoteConfig.applyToLibsignal(net, db: database.pool)
        if try await hasLinkAndSync() {
            try await socket.connect(listener: HoldingListener())
            try await linkAndSync(account, control: control, progress: onSync)
        }
        try await start(account, uploadOneTimeKeys: nil)
        await finishUnlinking()
        return session
    }

    /// Whether a link and sync is still to finish (the app shows its install screen first).
    public func isLinkAndSyncPending() async -> Bool { (try? await hasLinkAndSync()) ?? false }

    func start(_ account: Account, uploadOneTimeKeys linker: DeviceLinker?) async throws {
        isStarting = true
        defer {
            isStarting = false
            if unlinkPending {
                unlinkPending = false
                deviceWasRefused()
            }
        }
        try await startSession(account, uploadOneTimeKeys: linker)
    }

    private func startSession(_ account: Account, uploadOneTimeKeys linker: DeviceLinker?) async throws {
        // One session's workers at a time: a running session's are drained first. Two job
        // queues over one database would both run the same job.
        if session != nil {
            await stopWorkers()
            session = nil
        }
        // Sticker pack downloads run on their own JobQueue over the same `jobs` table (disjoint
        // queueTypes), so dozens of packs queued after link-and-sync never stall outgoing messages.
        let stickerJobs = JobQueue(database: database, owner: account)
        let jobs = JobQueue(database: database, owner: account, onPoke: { Task { await stickerJobs.wake() } })
        var http = HTTPClient(rootCertificatesDER: endpoints.rootCertificatesDER)
        http.storageURL = endpoints.storageURL
        let store = try AttachmentStore(root: directory.appendingPathComponent("attachments"))
        let services = AttachmentServices(store: store, uploader: AttachmentUploader(http: http, forms: socket), media: media)
        let messenger = Messenger(account: account, database: database, socket: socket, trustRoots: trustRoots, jobs: jobs, attachments: services)
        let mediaTier = config.backupServerPublicParams.map {
            BackupMediaTier(database: database, socket: socket, http: http, endpoints: endpoints, aci: account.aci, backupServerPublicParams: $0)
        }
        let downloads = AttachmentDownloadManager(db: database.pool, http: http, endpoints: endpoints, store: store, media: media, mediaTier: mediaTier)
        let credentials = GroupCredentials(account: account, socket: socket, db: database.pool, serverPublicParams: config.serverPublicParams,
                                           genericServerPublicParams: config.genericServerPublicParams)
        let groups = GroupsService(account: account, database: database, api: GroupsAPI(http: http, endpoints: endpoints, credentials: credentials),
                                   store: store)
        let storage = StorageService(account: account, database: database, socket: socket, http: http, endpoints: endpoints)
        let contactSync = ContactSync(database: database, http: http, endpoints: endpoints, parser: parser)
        let stickers = StickerService(account: account, database: database, http: http, endpoints: endpoints, store: store, media: media, parser: parser)
        let profiles = ProfileService(account: account, database: database, socket: socket, cdnURLs: endpoints.cdnURLs, http: http, store: store)
        await messenger.register()
        await stickers.register(on: stickerJobs, notify: jobs)
        await storage.register(on: jobs)
        await contactSync.register(on: jobs)
        await jobs.start()
        await stickerJobs.start()
        let receiver = MessageReceiver(account: account, database: database, trustRoots: trustRoots, parser: parser, jobs: jobs,
                                       groupRefresher: {
                                           await groups.refreshForMessage(masterKey: $0, revision: $1, groupChange: $2, timestamp: $3, deleteData: $4)
                                       })
        await groups.setOnChangeMessages { ids, conversationId in
            for id in ids { receiver.emit(.groupChange(messageId: id, conversationId: conversationId)) }
        }
        let params = config.serverPublicParams
        await groups.configure(credentials: { aci in try await profiles.expiringCredential(aci, serverPublicParams: params) },
                               sender: messenger.groupSender)
        // Storage-sync follow-ups run in the background (upstream queues them), four at a time,
        // so a large account's first sync does not wait for every profile and group fetch.
        let followUps = SessionWork()
        storage.setHooks(profileFetch: { ids in
            followUps.start(priority: .utility) {
                let failed = Mutex(0)
                await Self.forEach(ids, concurrency: 4) { id in
                    do { _ = try await profiles.fetch(id) } catch { failed.withLock { $0 += 1 } }
                }
                Self.diagnose("profiles fetched: \(ids.count), failed \(failed.withLock { $0 })")
            }
        }, groupUpdate: { keys in
            followUps.start(priority: .utility) {
                let failed = Mutex<[String]>([])
                await Self.forEach(keys, concurrency: 4) { mk in
                    do { _ = try await groups.update(try GroupKeys(masterKey: mk)) } catch { failed.withLock { $0.append(String(describing: error).prefix(80).description) } }
                }
                let f = failed.withLock { $0 }
                Self.diagnose("groups fetched: \(keys.count), failed \(f.count)\(f.isEmpty ? "" : ", first: \(f[0])")")
            }
        })
        let keyTransparency = KeyTransparencyService(account: account, database: database, socket: socket)
        let maintenance = Maintenance(database: database, store: store, keyTransparency: keyTransparency)
        // A deleted message's attachment files go as soon as its rows do.
        PendingFileDeleter.install(pool: database.pool, store: store, work: followUps)
        session = Session(account: account, jobs: jobs, stickerJobs: stickerJobs, messenger: messenger, receiver: receiver, profiles: profiles, storage: storage,
                          groups: groups, stickers: stickers, downloads: downloads, attachmentStore: store, http: http,
                          discovery: ContactDiscovery(net: net, database: database, socket: socket),
                          usernames: UsernameService(account: account, database: database, socket: socket),
                          profileWriter: ProfileWriter(account: account, database: database, socket: socket, profiles: profiles),
                          preKeys: PreKeyMaintenance(account: account, database: database, socket: socket), maintenance: maintenance,
                          keyTransparency: keyTransparency, followUps: followUps)
        // Files nothing refers to any more, while nothing is writing new ones yet.
        if let removed = try? await maintenance.cleanOrphans(), removed > 0 { Self.diagnose("orphaned attachment files removed: \(removed)") }
        // What an earlier run was still holding comes before what the server has now.
        receiver.processCached()
        do {
            try await socket.connect(listener: receiver)
        } catch {
            // Linking needs the connection now. A stored account starts anyway (offline, the
            // server unreachable): sends queue, and SocketManager keeps reconnecting.
            if linker != nil { throw error }
            Self.diagnose("chat connection failed, reconnecting in the background: \(String(describing: error).prefix(120))")
        }
        // Disappearing messages are deleted when their time is up (upstream
        // expiringMessagesDeletionService), expired pins unpinned, and once a week the
        // key-transparency self check runs.
        await maintenance.start()
        if let linker { try await linker.uploadOneTimePreKeys(for: account) }
        registerCapabilities(optionalPhoneNumber: account.number.isEmpty)
        startRemoteConfig()
        // UpdateKeysListener: now if a run is due, then checked hourly (a run is due every two days).
        let preKeys = PreKeyMaintenance(account: account, database: database, socket: socket)
        // The device password's weekly change is checked with them.
        let rotation = PasswordRotation(database: database, socket: socket)
        preKeyTask?.cancel()
        preKeyTask = Task.detached(priority: .utility) {
            while !Task.isCancelled {
                do {
                    if try await preKeys.runIfDue() { Self.diagnose("pre-keys: checked") }
                } catch {
                    Self.diagnose("pre-key update failed: \(String(describing: error).prefix(120))")
                }
                do {
                    if try await rotation.runIfDue() { Self.diagnose("device password changed") }
                } catch {
                    Self.diagnose("device password not changed: \(String(describing: error).prefix(120))")
                }
                try? await Task.sleep(for: .seconds(3600))
            }
        }
        try await downloads.start()
    }

    /// `refreshRemoteConfig`: at every start, then every two hours; a failed fetch is tried again
    /// after a minute. The values for libsignal apply to the connections opened after it, and our
    /// profile is written again as v2 once the server asks for that.
    func startRemoteConfig() {
        guard let writer = session?.profileWriter else { return }
        let socket = socket, net = net, pool = database.pool
        remoteConfigTask?.cancel()
        remoteConfigTask = Task.detached(priority: .utility) {
            var migrated = false
            while !Task.isCancelled {
                var wait: Duration = .seconds(2 * 3600)
                do {
                    let changed = try await RemoteConfig.refresh(socket: socket, db: pool)
                    try await RemoteConfig.applyToLibsignal(net, db: pool)
                    Self.diagnose("remote config: \(changed.count) changed")
                } catch {
                    Self.diagnose("remote config not refreshed: \(String(describing: error).prefix(120))")
                    wait = .seconds(60)
                }
                if !migrated, !Task.isCancelled {
                    do { migrated = try await writer.migrateToV2() } catch {
                        Self.diagnose("profile not written as v2: \(String(describing: error).prefix(120))")
                    }
                }
                try? await Task.sleep(for: wait)
            }
        }
    }

    /// `afterEveryLinkedStartup` → `updateCapabilities`: the server keeps the capabilities a
    /// device declared when it was linked, so each start declares the current set again (a
    /// device linked before one was added would otherwise never gain it). Upstream sends it
    /// after the first connection; until then, and on a network error, this retries.
    func registerCapabilities(optionalPhoneNumber: Bool) {
        let socket = socket
        // The REST route with the same map as at link time: libsignal's typed setCapabilities
        // works over HTTP/2 only, so not through its fallback proxies.
        let body = try? JSONSerialization.data(withJSONObject: DeviceLinker.capabilities(optionalPhoneNumber: optionalPhoneNumber),
                                               options: .sortedKeys)
        capabilitiesTask?.cancel()
        capabilitiesTask = Task.detached(priority: .utility) {
            while !Task.isCancelled {
                do {
                    _ = try await socket.authenticatedRequest("PUT", "/v1/devices/capabilities", json: body)
                    Self.diagnose("capabilities registered")
                    return
                } catch ChatRequestError.notConnected, SignalError.ioError, SignalError.connectionFailed,
                        SignalError.connectionTimeoutError, SignalError.webSocketError {
                    try? await Task.sleep(for: .seconds(10))
                } catch {
                    Self.diagnose("capabilities not registered: \(String(describing: error).prefix(120))")
                    return
                }
            }
        }
    }

    /// Fills in what an interrupted or partial first sync left out: every group with no stored
    /// state (its name, members, avatar) and every contact whose profile key we have but whose
    /// profile name we do not. Background work, four requests at a time.
    public func refreshIncomplete() async {
        guard let session else { return }
        let todo = try? await database.pool.read { db -> (groups: [Data], profiles: [String]) in
            var groups: [Data] = []
            for id in try String.fetchAll(db, sql: """
                SELECT id FROM conversations WHERE type = 'group' AND coalesce(json_extract(json, '$.left'), 0) = 0
                """) {
                if let stored = try GroupStore.load(db, conversationId: id), stored.state == nil { groups.append(stored.keys.masterKey) }
            }
            var profiles: [String] = []
            for row in try Row.fetchAll(db, sql: "SELECT serviceId, json, profileName FROM conversations WHERE type = 'private' AND serviceId IS NOT NULL") {
                let json = (try? MessageStore.jsonObject(row["json"] ?? "{}")) ?? [:]
                let hasName = !((json["profileName"] as? String) ?? (row["profileName"] as String?) ?? "").isEmpty
                // Never fetched, no name, or an avatar not downloaded yet (older builds kept only its CDN path).
                let avatar = json["profileAvatar"] as? [String: Any]
                let avatarPending = avatar != nil && avatar?["localKey"] == nil
                let stale = !hasName || avatarPending || json["profileLastFetchedAt"] == nil
                if json["profileKey"] != nil, stale, let id: String = row["serviceId"] { profiles.append(id) }
            }
            return (groups, profiles)
        }
        guard let todo else { return }
        Self.diagnose("refresh: \(todo.groups.count) groups without state, \(todo.profiles.count) profiles to fetch")
        let groupFailures = Mutex<[String]>([])
        let done = Mutex(0)
        let total = todo.groups.count
        await Self.forEach(todo.groups, concurrency: 4) { mk in
            let start = ContinuousClock.now
            var outcome = "ok"
            do {
                try await Self.withTimeout(.seconds(90)) { _ = try await session.groups.update(try GroupKeys(masterKey: mk)) }
            } catch {
                outcome = String(describing: error).prefix(80).description
                groupFailures.withLock { $0.append(outcome) }
            }
            let n = done.withLock { $0 += 1; return $0 }
            Self.diagnose("refresh: group \(n)/\(total) \(outcome) in \(ContinuousClock.now - start)")
        }
        let gf = groupFailures.withLock { $0 }
        Self.diagnose("refresh: groups done, failed \(gf.count)\(gf.isEmpty ? "" : ", first: \(gf[0])")")
        let profileFailures = Mutex(0)
        await Self.forEach(todo.profiles, concurrency: 4) { id in
            do { _ = try await session.profiles.fetch(id) } catch { profileFailures.withLock { $0 += 1 } }
        }
        Self.diagnose("refresh: profiles done, failed \(profileFailures.withLock { $0 })")
    }

    /// Diagnostics for the app's log (counts and error kinds only, never content).
    public static let diagnostics = Mutex<(@Sendable (String) -> Void)?>(nil)
    static func diagnose(_ line: String) { diagnostics.withLock { $0 }?(line) }

    struct TimedOut: Error, CustomStringConvertible { var description: String { "timed out" } }

    /// `body`, or `TimedOut` after `limit` (the body is cancelled).
    static func withTimeout(_ limit: Duration, _ body: @escaping @Sendable () async throws -> Void) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await body() }
            group.addTask { try await Task.sleep(for: limit); throw TimedOut() }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    /// Runs `body` over `items`, at most `concurrency` at once.
    static func forEach<T: Sendable>(_ items: [T], concurrency: Int, _ body: @escaping @Sendable (T) async -> Void) async {
        await withTaskGroup(of: Void.self) { group in
            var next = 0
            for _ in 0..<min(concurrency, items.count) {
                let item = items[next]
                next += 1
                group.addTask { await body(item) }
            }
            while await group.next() != nil, next < items.count, !Task.isCancelled {
                let item = items[next]
                next += 1
                group.addTask { await body(item) }
            }
        }
    }

    /// The receive pipeline's events, with groups kept current and downloads nudged.
    public func events() -> AsyncStream<ReceiveEvent> {
        guard let session else { return AsyncStream { $0.finish() } }
        let (stream, sink) = AsyncStream<ReceiveEvent>.makeStream()
        let admitted = session.followUps.start {
            for await e in session.receiver.events {
                guard !Task.isCancelled else { break }
                if case .message = e { await session.downloads.tick() }
                // Accepted or blocked on another device.
                if case .sync("messageRequestResponse", _) = e {
                    session.followUps.start { await session.groups.downloadDeferredAvatars() }
                }
                if case .groupContext(let masterKey, let revision, let change, let deleteData, _, let timestamp) = e, let keys = try? GroupKeys(masterKey: masterKey) {
                    _ = try? await session.groups.update(keys, newRevision: revision, groupChange: change, timestamp: timestamp, deleteData: deleteData)
                }
                if !Task.isCancelled { sink.yield(e) }
            }
            sink.finish()
        }
        if !admitted { sink.finish() }
        return stream
    }
}
