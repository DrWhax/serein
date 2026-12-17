// The update check (docs/updates.md, macOS stage 1: check and notify). Builds for the dmg channel
// carry `SereinUpdates` in Info.plist and the TUF repository's trusted root as
// Resources/update-root.json (Tools/build-app.sh); other builds never check.
//
// SignalUpdateChecker.xpc does all fetching and parsing. The app keeps the metadata the service
// trusts (one file per role, in its container) and passes it back on the next check, so rollback
// and freeze protection carry across launches. A release is offered only if it is newer than
// this build and not older than the newest version seen before (the version floor), and the
// banner's download is the disk image whose length and SHA-256 the signed manifest gives, saved
// where the user picks. Installing stays manual until there is a Developer ID (stage 2).

#if os(macOS)
import AppKit
import Foundation
import MediaXPCInterface
import Observation
import SignalUI
import UniformTypeIdentifiers

@MainActor @Observable final class UpdateController {
    struct Config: Sendable {
        let repository: URL
        let target: String
        let downloadPrefix: String
        let root: Data

        static func fromBundle(_ bundle: Bundle = .main) -> Config? {
            guard let d = bundle.object(forInfoDictionaryKey: "SereinUpdates") as? [String: String],
                  let repository = d["repository"].flatMap(URL.init(string:)), repository.scheme == "https", repository.absoluteString.hasSuffix("/"),
                  let target = d["target"], !target.isEmpty,
                  let prefix = d["downloadPrefix"], prefix.hasPrefix("https://"), prefix.hasSuffix("/"),
                  let rootURL = bundle.url(forResource: "update-root", withExtension: "json"), let root = try? Data(contentsOf: rootURL)
            else { return nil }
            return Config(repository: repository, target: target, downloadPrefix: prefix, root: root)
        }
    }

    enum Phase: Equatable { case idle, available, downloading, downloaded }

    let config: Config?
    let current: ReleaseVersion?
    private(set) var phase: Phase = .idle
    private(set) var manifest: ReleaseManifest?
    /// Why the last check failed (expired metadata, a signature, the network), for Settings and the log.
    private(set) var lastFailure: String?
    private(set) var lastSuccess: Date?
    /// The verified disk image, once downloaded.
    private var image: Data?
    /// "Ignore update": hidden until a newer version is offered.
    private var dismissedVersion: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private lazy var client = UpdateCheckerClient()

    /// Preferences → "Automatically download updates" (upstream's `autoDownloadUpdate`).
    var autoDownload = UserDefaults.standard.object(forKey: "autoDownloadUpdate") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoDownload, forKey: "autoDownloadUpdate") }
    }

    var isSupported: Bool { config != nil && current != nil }

    init(bundle: Bundle = .main) {
        config = Config.fromBundle(bundle)
        current = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).flatMap(ReleaseVersion.init)
    }

    /// Checks a few minutes after launch, then about once a day (at a random time, so checks
    /// do not line up into a pattern).
    func start() {
        guard isSupported, task == nil else { return }
        task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Double.random(in: 30 ... 300)))
            while !Task.isCancelled {
                await self?.check()
                try? await Task.sleep(for: .seconds(Double.random(in: 20 * 3600 ... 28 * 3600)))
            }
        }
    }

    // MARK: checking

    func check() async {
        guard let config, let current else { return }
        let reply: UpdateCheckReply
        do {
            reply = try await client.check(repository: config.repository, target: config.target, trusted: loadTrusted(config))
        } catch {
            note(failure: "service: \(error)")
            return
        }
        saveTrusted(reply.trusted)
        if let failure = reply.failure {
            note(failure: failure)
            return
        }
        guard let offered = reply.manifest else { return }
        let m: ReleaseManifest
        do { m = try offered.validated(urlPrefix: config.downloadPrefix) } catch {
            note(failure: "manifest outside \(config.downloadPrefix)")
            return
        }
        lastFailure = nil
        lastSuccess = Date()
        guard let version = ReleaseVersion(m.version), let minOS = ReleaseVersion(m.minimumSystemVersion) else { return }
        let floor = highestSeen
        if floor.map({ version > $0 }) ?? true { highestSeen = version }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let thisOS = ReleaseVersion("\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)")!
        guard version > current, floor.map({ version >= $0 }) ?? true, minOS <= thisOS else {
            if version <= current { reset() }
            return
        }
        if manifest?.version != m.version {
            image = nil
            phase = .available
        }
        manifest = m
        if autoDownload, phase == .available { await download() }
    }

    func note(failure: String) {
        lastFailure = failure
        SignalSession.trace("updates: check failed: \(failure)")
    }

    func reset() {
        manifest = nil
        image = nil
        phase = .idle
    }

    func download() async {
        guard let m = manifest, phase == .available else { return }
        phase = .downloading
        do {
            image = try await client.download(m)
            phase = .downloaded
        } catch {
            phase = .available
            note(failure: "download: \(error)")
        }
    }

    // MARK: the banner

    /// DialogUpdate's state, or nil for no banner. Stage 1 never restarts the app, so a downloaded
    /// image keeps the "click to download" banner, which then saves it.
    var dialogType: UpdateDialogType? {
        guard let m = manifest, dismissedVersion != m.version else { return nil }
        switch phase {
        case .idle: return nil
        case .available, .downloaded: return .downloadReady
        case .downloading: return .downloading
        }
    }

    /// The banner's click: download if needed, then save.
    func startUpdate() {
        Task {
            if phase == .available { await download() }
            if phase == .downloaded { save() }
        }
    }

    func snooze() { dismissedVersion = manifest?.version }

    func save() {
        guard let m = manifest, let image, m.matches(image) else { return }
        let name = m.url.lastPathComponent.hasSuffix(".dmg") ? m.url.lastPathComponent : "Serein-\(m.version).dmg"
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        guard let dest = DesktopActions.saveFile(named: name, directory: downloads, types: [UTType(filenameExtension: "dmg") ?? .diskImage]) else { return }
        do {
            try image.write(to: dest, options: .atomic)
            DesktopActions.revealFile(dest.path)
        } catch {
            note(failure: "save: \(error)")
        }
    }

    // MARK: stored state

    var highestSeen: ReleaseVersion? {
        get { (UserDefaults.standard.string(forKey: "updateHighestVersion")).flatMap(ReleaseVersion.init) }
        set { UserDefaults.standard.set(newValue?.description, forKey: "updateHighestVersion") }
    }

    /// Application Support/serein-updates/<role as hex>.json (role names come from metadata).
    var directory: URL? {
        try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("serein-updates", isDirectory: true)
    }

    static func fileName(_ role: String) -> String { role.utf8.map { String($0, radix: 16).leftPadded(to: 2) }.joined() + ".json" }

    func loadTrusted(_ config: Config) -> [TrustedMetadata] {
        var out: [TrustedMetadata] = []
        if let dir = directory, let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
            for name in names where name.hasSuffix(".json") {
                let hex = Array(name.dropLast(5).utf8)
                guard hex.count % 2 == 0, hex.count <= 510,
                      let bytes = try? Data(contentsOf: dir.appendingPathComponent(name)), bytes.count <= 8 << 20 else { continue }
                var role = [UInt8]()
                var k = 0
                while k < hex.count, let b = UInt8(String(decoding: hex[k ..< k + 2], as: UTF8.self), radix: 16) {
                    role.append(b)
                    k += 2
                }
                guard k == hex.count, let r = String(validating: role, as: UTF8.self) else { continue }
                out.append(TrustedMetadata(role: r, bytes: bytes))
            }
        }
        // The bundled root starts the chain; a stored root is the same or newer.
        if !out.contains(where: { $0.role == "root" }) { out.append(TrustedMetadata(role: "root", bytes: config.root)) }
        return out
    }

    func saveTrusted(_ trusted: [TrustedMetadata]) {
        guard let dir = directory else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for t in trusted {
            try? t.bytes.write(to: dir.appendingPathComponent(Self.fileName(t.role)), options: .atomic)
        }
    }
}

private extension String {
    func leftPadded(to n: Int) -> String { count >= n ? self : String(repeating: "0", count: n - count) + self }
}
#endif
