// serein-tuf: the tuf-conformance client-under-test CLI (CLIENT-CLI.md in
// theupdateframework/tuf-conformance) over TUFClient. A test tool only: it is not in the app.
//
//   serein-tuf --metadata-dir DIR init TRUSTED_ROOT
//   serein-tuf --metadata-dir DIR --metadata-url URL refresh
//   serein-tuf --metadata-dir DIR --metadata-url URL --target-name P [...] --target-base-url URL --target-dir DIR download
//
// The reference time is now, or SEREIN_TUF_TIME (seconds since 1970) when set: the suite runs
// the client under `faketime`, and Tools/tuf-conformance.sh puts a stand-in on PATH that sets it.

import Foundation
import TUFClient

final class DirectoryStore: TUFStore {
    let dir: URL
    init(_ dir: URL) { self.dir = dir }
    func url(_ role: String) -> URL { dir.appendingPathComponent("\(TUFQuote.component(role)).json") }
    func load(_ role: String) -> [UInt8]? { (try? Data(contentsOf: url(role))).map { Array($0) } }
    func save(_ role: String, _ bytes: [UInt8]) throws { try Data(bytes).write(to: url(role), options: .atomic) }
}

struct HTTPRemote: TUFRemote {
    let metadataBase: String
    let targetBase: String?

    func fetch(_ location: TUFLocation, maxLength: Int) async throws -> [UInt8]? {
        let s: String
        switch location {
        case .metadata(let p): s = metadataBase + p
        case .target(let p):
            guard let targetBase else { throw TUFError.download("no target base URL") }
            s = targetBase + p
        }
        guard let url = URL(string: s) else { throw TUFError.download("bad URL \(s)") }
        let (bytes, response) = try await URLSession.shared.bytes(from: url)
        guard let http = response as? HTTPURLResponse else { throw TUFError.download("not HTTP") }
        if http.statusCode == 403 || http.statusCode == 404 { return nil }
        guard http.statusCode == 200 else { throw TUFError.download("HTTP \(http.statusCode) for \(s)") }
        var out: [UInt8] = []
        for try await b in bytes {
            out.append(b)
            if out.count > maxLength { throw TUFError.tooLarge(s) }
        }
        return out
    }
}

func slash(_ s: String) -> String { s.hasSuffix("/") ? s : s + "/" }

var metadataDir: String?, metadataURL: String?, targetBase: String?, targetDir: String?
var targetNames: [String] = []
var positional: [String] = []
var args = CommandLine.arguments.dropFirst()
while let a = args.popFirst() {
    switch a {
    case "--metadata-dir": metadataDir = args.popFirst()
    case "--metadata-url": metadataURL = args.popFirst()
    case "--target-name": if let n = args.popFirst() { targetNames.append(n) }
    case "--target-base-url": targetBase = args.popFirst()
    case "--target-dir": targetDir = args.popFirst()
    default: positional.append(a)
    }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("serein-tuf: \(message)\n".utf8))
    exit(1)
}

guard let metadataDir, let command = positional.first else { fail("usage: see the header of serein-tuf/main.swift") }
let store = DirectoryStore(URL(fileURLWithPath: metadataDir))
let now = ProcessInfo.processInfo.environment["SEREIN_TUF_TIME"].flatMap { Int64($0) } ?? Int64(Date().timeIntervalSince1970)

switch command {
case "init":
    guard positional.count == 2, let data = FileManager.default.contents(atPath: positional[1]) else { fail("init needs a trusted root") }
    do { try store.save("root", Array(data)) } catch { fail("\(error)") }

case "refresh":
    guard let metadataURL else { fail("refresh needs --metadata-url") }
    do {
        let updater = try TUFUpdater(store: store, remote: HTTPRemote(metadataBase: slash(metadataURL), targetBase: nil), now: now)
        try await updater.refresh()
    } catch { fail("refresh: \(error)") }

case "download":
    guard let metadataURL, let targetBase, let targetDir, !targetNames.isEmpty else { fail("download needs --metadata-url, --target-name, --target-base-url and --target-dir") }
    do {
        let updater = try TUFUpdater(store: store, remote: HTTPRemote(metadataBase: slash(metadataURL), targetBase: slash(targetBase)), now: now)
        try await updater.refresh()
        for name in targetNames {
            guard let info = try await updater.targetInfo(name) else { fail("no target \(name)") }
            let dest = URL(fileURLWithPath: targetDir).appendingPathComponent(TUFQuote.component(name))
            if let cached = try? Data(contentsOf: dest), (try? info.verify(Array(cached))) != nil { continue }
            try Data(try await updater.download(info)).write(to: dest, options: .atomic)
        }
    } catch { fail("download: \(error)") }

default:
    fail("unknown command \(command)")
}
