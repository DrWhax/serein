// The probe host (Tools/check-sandbox-profile.sh), compiled together with MediaXPCInterface's
// sources so it talks to the services exactly as the app does (and signed with the app's
// identifier, which the services require of their clients):
//   1. each probe service (one per profile) reports what it could do;
//   2. the real SignalMediaDecoder.xpc decodes every kind of media under its profile;
//   3. the real SignalLinkPreviewFetcher.xpc fetches a page (live network) and has it parsed by
//      the real SignalLinkPreviewParser.xpc, which refuses HTML from the host itself;
//   4. the real SignalGifSearch.xpc lists trending GIFs through Signal's content proxy;
//   5. the real SignalMessageParser.xpc parses a message into a tree (in a child process of the
//      session's own), inflates and parses a streamed backup there, and serves new sessions (new
//      children) without waiting.
// With --refused it only checks that the services turn it away (a copy signed otherwise).
// Prints a line per check; exits non-zero when any check fails.
// Arguments: probe service names, then "--", then media files (by extension).

import Foundation

/// One probe service's report (its HTTPS probe alone may take 20 s).
func probe(_ name: String) async -> String {
    do {
        let peer = XPCPeer.requirement(identifier: name, sameTeam: Bundle.main.object(forInfoDictionaryKey: XPCPeer.sameTeamKey) as? Bool == true)
        let report = try await XPCChannel(.service(name), peer: peer, timeout: .seconds(120))
            .request(XPCMessage(payload: Data(String(getpid()).utf8)), maxReply: 1 << 20) { try $0.result() }
        return String(decoding: report, as: UTF8.self)
    } catch { return "xpc error: \(error)" }
}

/// Mirrors of MessageParsing's request and tree (the wire format goes by field names and types).
enum MessageParseKind: String, Codable { case content, contactDetails, stickerManifest, backupData, backupEnd }
struct MessageParseRequest: Codable {
    var kind: MessageParseKind
    var bytes: Data
    var requestID = UUID().uuidString
    var sourceID = UUID().uuidString
}
struct MessageParseReply: Decodable {
    let kind: MessageParseKind
    let requestID: String
    let sourceID: String
    let trees: [ProtoTree]
}
struct ProtoTree: Codable {
    enum Kind: UInt8, Codable { case message = 0, varint, fixed32, fixed64, bytes }
    struct Node: Codable, Equatable { var p: UInt32; var f: UInt32; var k: Kind; var v: UInt64; var d: Data }
    var nodes: [Node]
}
let messageParserName = "org.signalsafe.SignalMessageParser"
/// Content { dataMessage { body: "hi" } }, parsed by the service on `channel`.
func parseMessage(_ channel: XPCChannel) async throws -> [ProtoTree] {
    try await parse(channel, .content, Data([0x0A, 0x04, 0x0A, 0x02, 0x68, 0x69]))
}
func parse(_ channel: XPCChannel, _ kind: MessageParseKind, _ bytes: Data) async throws -> [ProtoTree] {
    let request = MessageParseRequest(kind: kind, bytes: bytes)
    let reply = try Wire.decode(MessageParseReply.self, try await channel.send(Wire.encode(request), maxReply: 1 << 20), maxBytes: 1 << 20)
    guard reply.kind == kind, reply.requestID == request.requestID, reply.sourceID == request.sourceID else {
        throw MediaProcessingError.invalidResult
    }
    return reply.trees
}
/// gzip(BackupInfo { version: 1 }, Frame { chat { id: 7 } }), delimited (Python's gzip, mtime 0).
let backupGzip = Data([0x1F, 0x8B, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0xFF, 0x63, 0xE2, 0x60, 0x64, 0x91, 0x62, 0xE2, 0x60, 0x07, 0x00,
                       0x28, 0x9F, 0xA9, 0x40, 0x08, 0x00, 0x00, 0x00])

var failed = false
@MainActor func check(_ what: String, _ body: () async throws -> String) async {
    do { print("ok: \(what): \(try await body())") } catch {
        print("FAILED: \(what): \(error)")
        failed = true
    }
}

let args = CommandLine.arguments.dropFirst()
let parserPeer = XPCPeer.required(.messageParser, by: "ProbeHost")
if args.first == "--parser-only" || args.first == "--parser-refused" {
    let channel = XPCChannel(.service(messageParserName), peer: parserPeer, timeout: .seconds(10))
    let refused = args.first == "--parser-refused"
    do {
        let trees = try await parseMessage(channel)
        guard !refused, trees.count == 1, trees[0].nodes.last?.d == Data("hi".utf8) else { exit(1) }
        print("ok: expected host received the parser reply")
    } catch XPCServiceError.lost where refused {
        print("ok: parser refused the other host")
    } catch {
        print("unexpected parser result: \(error)")
        exit(1)
    }
    exit(0)
}
if args.first == "--refused" {
    // Signed with another identifier: every service must refuse the connection.
    let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    let refusedDecoder = (try? await MediaXPCClient(timeout: .seconds(10)).imageInfo(png)) == nil
    let refusedFetcher = (try? await LinkPreviewFetcherClient(timeout: .seconds(10)).page("https://signal.org/")) == nil
    let refusedGifs = (try? await GifSearchClient(timeout: .seconds(10)).trending(limit: 1, offset: nil)) == nil
    let refusedVoice = (try? await MediaXPCClient(timeout: .seconds(10)).startVoiceNote(sampleRate: 48_000)) == nil
    let refusedParser = (try? await parseMessage(XPCChannel(.service(messageParserName), peer: parserPeer, timeout: .seconds(10)))) == nil
    print("\(refusedDecoder ? "refused" : "SERVED"): decoder; \(refusedFetcher ? "refused" : "SERVED"): fetcher; \(refusedGifs ? "refused" : "SERVED"): gifs; "
          + "\(refusedVoice ? "refused" : "SERVED"): voice notes; \(refusedParser ? "refused" : "SERVED"): message parser")
    exit(refusedDecoder && refusedFetcher && refusedGifs && refusedVoice && refusedParser ? 0 : 1)
}
let probes = args.prefix { $0 != "--" }
let files = args.drop { $0 != "--" }.dropFirst().map { URL(fileURLWithPath: $0) }

for name in probes {
    let out = await probe(name)
    print(out.split(separator: "\n").map { "\(name) \($0)" }.joined(separator: "\n"))
    if out.hasPrefix("xpc error") { failed = true }
}

let media = MediaXPCClient(timeout: .seconds(60))
for url in files {
    let bytes = try Data(contentsOf: url)
    let name = url.lastPathComponent
    switch url.pathExtension.lowercased() {
    case "png", "jpg", "gif", "webp":
        await check("\(name) imageInfo") { let i = try await media.imageInfo(bytes); return "\(i.width)×\(i.height)" }
        await check("\(name) displayImage") { let d = try await media.displayImage(bytes, maxDimension: 256); return "\(d.width)×\(d.height)" }
        await check("\(name) thumbnail") { let t = try await media.thumbnail(bytes, size: 150); return "\(t.width)×\(t.height)" }
        let type = ["png": "image/png", "jpg": "image/jpeg", "gif": "image/gif", "webp": "image/webp"][url.pathExtension.lowercased()] ?? ""
        if type != "image/gif" {
            await check("\(name) scaleForSending") { let s = try await media.scaleForSending(bytes, contentType: type, level: .one); return "\(s.contentType) \(s.data.count) bytes" }
        }
        await check("\(name) stripMetadata") { "\(try await media.stripMetadata(bytes, contentType: type).count) bytes" }
        if type == "image/png" {
            await check("\(name) stickerImage") { let s = try await media.stickerImage(bytes); return "\(s.contentType) \(s.data.count) bytes" }
        }
    case "avif":
        await check("\(name) imageInfo") { let i = try await media.imageInfo(bytes); return "\(i.width)×\(i.height)" }
        await check("\(name) displayImage") { let d = try await media.displayImage(bytes, maxDimension: 256); return "\(d.width)×\(d.height)" }
        await check("\(name) stripMetadata") { "\(try await media.stripMetadata(bytes, contentType: "image/avif").count) bytes" }
    case "heic":
        await check("\(name) convertHEIC") { let j = try await media.convertHEIC(bytes); return "\(j.width)×\(j.height) JPEG \(j.data.count) bytes" }
        await check("\(name) stripMetadata") { "\(try await media.stripMetadata(bytes, contentType: "image/heic").count) bytes" }
    case "mp3", "m4a", "aac":
        await check("\(name) audioSummary") { let s = try await media.audioSummary(bytes); return "\(s.duration) s" }
        await check("\(name) decodeAudio") { let c = try await media.decodeAudio(bytes, startFrame: 0, maxFrames: 8192); return "\(c.samples.count) bytes of samples" }
    case "mp4":
        await check("\(name) videoInfo") { let i = try await media.videoInfo(bytes); return "\(i.width)×\(i.height)" }
        await check("\(name) posterFrame") { let p = try await media.posterFrame(bytes); return "\(p.width)×\(p.height)" }
        await check("\(name) play") {
            let (session, _) = try await media.openVideo(bytes)
            var frames = try await media.videoFrames(session, count: 8).count
            try await media.seekVideo(session, to: 0)
            frames += try await media.videoFrames(session, count: 4).count
            await media.closeVideo(session)
            return "\(frames) frames"
        }
    default:
        print("skipped: \(name)")
    }
}
await check("voice note") {
    let session = try await media.startVoiceNote(sampleRate: 44_100)
    let tone = (0..<44_100).map { Float(sin(Double($0) * 2 * Double.pi * 440 / 44_100)) * 0.3 }
    try await media.appendVoiceNote(session, samples: tone)
    let note = try await media.finishVoiceNote(session)
    return "\(note.data.count) bytes mp3"
}
// Recording from the microphone, in the voice-note service under its profile (the microphone
// is this terminal's: without it the service is refused permission, which is noted, not failed).
await check("voice note from the microphone") {
    let session: UUID
    do { session = try await media.recordVoiceNote() } catch MediaProcessingError.undecodable(let why) where why.contains("no microphone permission") {
        return "not run: this terminal does not have the microphone"
    }
    var levels = 0
    for _ in 0..<12 {
        try await Task.sleep(for: .milliseconds(100))
        levels += try await media.voiceNoteProgress(session).levels.count
    }
    let note = try await media.finishVoiceNote(session)
    guard levels > 0, note.duration > 0.5 else { throw MediaProcessingError.invalidResult }
    return "\(note.duration) s, \(levels) levels, \(note.data.count) bytes mp3"
}
// Recording is the voice-note service's alone: the decoder, asked directly, refuses.
await check("decoder refuses voice notes") {
    let direct = MediaXPCClient(timeout: .seconds(10), voice: .service(MediaXPCClient.serviceName), voicePeer: XPCPeer.requirement(.decoder))
    return (try? await direct.startVoiceNote(sampleRate: 48_000)) == nil ? "refused" : "SERVED"
}

// The app's path: the fetcher fetches, the parser (reached through the endpoint the parser
// hands out) parses, and only fields come back.
let previews = LinkPreviewFetcherClient(timeout: .seconds(60))
let site = ProcessInfo.processInfo.environment["SANDBOX_CHECK_SITE"] ?? "https://signal.org/"
await check("link preview fetch") {
    guard let p = try await previews.page(site), !p.title.isEmpty else { throw MediaProcessingError.invalidResult }
    return "\(p.title.prefix(40)), image \(p.imageHref != nil)"
}
// The parser takes no HTML from the app: its service only hands out the endpoint.
await check("parser refuses html from the app") {
    let direct = LinkPreviewParserClient(.service(LinkPreviewParserClient.serviceName), peer: XPCPeer.requirement(.parser), timeout: .seconds(10))
    if (try? await direct.linkPreviewHTML(Data("<title>x</title>".utf8), httpCharset: nil)) != nil { throw MediaProcessingError.invalidResult }
    return "refused"
}
await check("gif search") {
    let page = try await GifSearchClient(timeout: .seconds(60)).trending(limit: 4, offset: nil)
    return "\(page.gifs.count) gifs"
}
let parserChannel = XPCChannel(.service(messageParserName), peer: parserPeer, timeout: .seconds(10))
let expected = [ProtoTree.Node(p: 0, f: 0, k: .message, v: 0, d: Data()), ProtoTree.Node(p: 0, f: 1, k: .message, v: 0, d: Data()),
                ProtoTree.Node(p: 1, f: 1, k: .bytes, v: 0, d: Data("hi".utf8))]
await check("message parser") {
    let trees = try await parseMessage(parserChannel)
    guard trees.count == 1, trees[0].nodes == expected else { throw MediaProcessingError.invalidResult }
    return "\(trees[0].nodes.count) nodes"
}
// A link-and-sync backup, in two pieces: the child inflates it as it comes (its gzip under the
// service's profile), the records come back once complete, and the end is checked.
await check("message parser backup") {
    let channel = XPCChannel(.service(messageParserName), peer: parserPeer, timeout: .seconds(10))
    defer { channel.reset() }
    var trees = try await parse(channel, .backupData, backupGzip.prefix(13))
    trees += try await parse(channel, .backupData, backupGzip.dropFirst(13))
    trees += try await parse(channel, .backupData, Data())
    let info = [ProtoTree.Node(p: 0, f: 0, k: .message, v: 0, d: Data()), ProtoTree.Node(p: 0, f: 1, k: .varint, v: 1, d: Data())]
    let frame = [ProtoTree.Node(p: 0, f: 0, k: .message, v: 0, d: Data()), ProtoTree.Node(p: 0, f: 3, k: .message, v: 0, d: Data()),
                 ProtoTree.Node(p: 1, f: 1, k: .varint, v: 7, d: Data())]
    guard trees.map(\.nodes) == [info, frame] else { throw MediaProcessingError.undecodable("backup trees \(trees.map(\.nodes))") }
    guard try await parse(channel, .backupEnd, Data()).isEmpty else { throw MediaProcessingError.invalidResult }
    return "2 records"
}
// A session ends with each source; the next gets a child of its own straight away (launchd
// would make a new service process wait ten seconds).
await check("message parser fresh session") {
    var slowest = Duration.zero
    for _ in 0..<10 {
        parserChannel.reset()
        let t0 = ContinuousClock.now
        let trees = try await parseMessage(parserChannel)
        guard trees.count == 1, trees[0].nodes == expected else { throw MediaProcessingError.invalidResult }
        slowest = max(slowest, ContinuousClock.now - t0)
    }
    guard slowest < .seconds(1) else { throw MediaProcessingError.undecodable("a fresh session took \(slowest)") }
    return "10 sessions, the slowest in \(slowest)"
}
exit(failed ? 1 : 0)
