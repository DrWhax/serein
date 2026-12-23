import Foundation
import GRDB
import SignalProtos
import Testing
@testable import SignalCore

@Suite(.serialized) struct DesktopScenarioTests {
    private struct Step: Decodable {
        let index, x, y: Int
        let op: String
        let states: [[Int]]
    }

    private struct Cases: Decodable {
        let tag: String
        let groups, reactions, receipts, attachments, stories, sync: [[Int]]
        let schedules: [[Step]]
    }

    private func fixture() throws -> Cases {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../../")
        let bytes = try Data(contentsOf: root.appendingPathComponent("Verification/System/desktop-scenarios.json"))
        let cases = try JSONDecoder().decode(Cases.self, from: bytes)
        let pin = try String(contentsOf: root.appendingPathComponent("Tools/upstream-desktop.txt"), encoding: .utf8)
        try #require(cases.tag == pin.trimmingCharacters(in: .whitespacesAndNewlines))
        return cases
    }

    private let statuses = ["Failed","Pending","Sent","Delivered","Read","Viewed","Skipped"]

    @Test func desktopGroupAndSync() throws {
        let rows = try fixture()
        try #require(rows.groups.count == 32 && rows.sync.count == 6)
        for row in rows.groups {
            var state = GroupV2State()
            let m = row[0]
            if m & 1 != 0 { state.membersV2.append(.init(aci: "me", role: 1, joinedAtVersion: 1)) }
            if m & 2 != 0 { state.membersV2.append(.init(aci: "peer", role: m & 16 != 0 ? 2 : 1, joinedAtVersion: 1)) }
            state.terminated = m & 4 != 0
            state.announcementsOnly = m & 8 != 0
            #expect(MessageReceiver.mayPost("peer", in: state, ourAci: "me") == (row[1] == 1), "group \(row)")
        }
        for row in rows.sync {
            let allowed = MessageReceiver.acceptsLinkedSync(sender: row[0] == 1 ? "me" : "other", device: UInt32(row[1]),
                                                            ourAci: "me", localDevice: 1)
            #expect(allowed == (row[2] == 1), "sync \(row)")
        }
    }

    @Test func desktopAttachmentsAndStories() throws {
        let rows = try fixture()
        try #require(rows.attachments.count == 384 && rows.stories.count == 16)
        let types = ["image/png","video/mp4","audio/aac","application/pdf","audio/aac","image/webp"]
        for row in rows.attachments {
            var a = MessageAttachment(contentType: types[row[0]], size: row[1])
            if row[0] == 4 { a.flags = MessageAttachment.flagVoiceMessage }
            var settings = AttachmentPolicy.AutoDownload()
            settings.photos = row[3] == 1
            settings.audio = settings.photos
            settings.videos = settings.photos
            settings.documents = settings.photos
            let allowed = AttachmentPolicy.shouldAutoDownload(a, type: row[0] == 5 ? .sticker : .attachment,
                                                              settings: settings, maxAutoDownload: row[2])
            #expect(allowed == (row[4] == 1), "attachment \(row)")
        }
        let (db,url) = try LinkedClient.temporaryDatabase()
        defer { try? FileManager.default.removeItem(at: url) }
        try db.pool.read { db in
            for row in rows.stories {
                let m = row[0]
                let list = StoryDistributionLists.List(id: m & 1 != 0 ? StoryStore.myStoryId : "other", name: "test",
                    allowsReplies: true, isBlockList: m & 2 != 0, members: m & 4 != 0 ? ["peer"] : [], deletedAt: nil)
                let audience = StoryDistributionLists.recipients(db, list: list, signalConnections: m & 8 != 0 ? ["peer"] : [])
                #expect(audience.contains("peer") == (row[1] == 1), "story \(row)")
            }
        }
    }

    @Test func desktopReactionsAndReceipts() throws {
        let rows = try fixture()
        try #require(rows.reactions.count == 112 && rows.receipts.count == 21)
        let (db,url) = try LinkedClient.temporaryDatabase()
        defer { try? FileManager.default.removeItem(at: url) }
        try db.pool.write { db throws -> Void in
            let account = LinkAndSyncUnitTests.account(), peer = UUID().uuidString.lowercased()
            try account.save(db)
            let contact = try MessageStore.privateConversation(db, serviceId: peer)
            let group = try GroupStore.conversation(db, keys: GroupKeys.generate())
            for (index,row) in rows.reactions.enumerated() {
                let mask = row[0], outgoing = mask & 1 != 0
                var state = GroupV2State()
                state.revision = index
                state.membersV2 = [GroupMember(aci: account.aci, role: 1, joinedAtVersion: 0)]
                if mask & 2 != 0 { state.membersV2.append(.init(aci: peer, role: 1, joinedAtVersion: 0)) }
                try GroupStore.save(db, conversationId: group.conversationId, state: state, ourAci: account.aci)
                try BlockedList.serviceIds.set(db, peer, blocked: mask & 4 != 0)
                try BlockedList.groups.set(db, group.keys.groupIdBase64, blocked: mask & 8 != 0)
                let sent = UInt64(index + 1000), author = outgoing ? account.aci : peer
                let id = try MessageStore.insert(db, .init(conversationId: group.conversationId, type: outgoing ? "outgoing" : "incoming",
                    body: "test", sentAt: sent, source: author, sourceDevice: 1, serverGuid: nil, serverTimestamp: nil, unidentified: false,
                    extra: ["sendStateByConversationId": [contact: ["status": statuses[row[1]]]]]))
                let target = try #require(try MessageModifiers.target(db, author: author, sentAt: sent))
                try #require(target.id == id)
                var reaction = Signalservice_DataMessage.Reaction()
                reaction.emoji = "👍"
                let context = ModifierContext(sender: peer, timestamp: sent+1, serverTimestamp: sent+1,
                                              conversationId: group.conversationId, source: .someoneElse)
                let allowed = try MessageModifiers.applyReaction(db, target, reaction, context, ourAci: account.aci)
                #expect(allowed == (row[2] == 1), "reaction \(row)")
            }
            // The reducer fixture describes a receipt once selected. Desktop
            // defers receipts for pending or failed recipients before that step.
            struct Targets: Decodable { let receiptTargets: [Bool] }
            let dir = URL(fileURLWithPath: SystemOracle.path).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            let targets = try JSONDecoder().decode(Targets.self, from: Data(contentsOf:
                dir.appendingPathComponent("desktop-acknowledgements.json"))).receiptTargets
            try #require(targets.count == 6)
            for (index,row) in rows.receipts.enumerated() {
                let sent = UInt64(index+1)
                let id = try Self.outgoing(db, chat: contact, sent: sent, status: statuses[row[0]])
                let kinds: [ReceiptKind] = [.delivery, .read, .viewed]
                let count = try MessageStore.applyReceipt(db, kind: kinds[row[1]], from: peer, timestamps: [sent],
                                                         includeMessages: true, includeStories: false)
                let status = try Self.status(db, id: id, chat: contact)
                if row[0] < targets.count && !targets[row[0]] {
                    #expect(count == 0 && status == statuses[row[0]], "early receipt \(row)")
                    try MessageStore.updateJSON(db, messageId: id) { json in
                        try RevisionState.accepted(&json, cid: contact, sealed: false)
                    }
                    let after = try Self.status(db, id: id, chat: contact)
                    #expect(row[3] == 1 && after == statuses[row[2]], "released receipt \(row)")
                } else {
                    #expect(count == row[3] && status == statuses[row[2]], "receipt \(row)")
                }
            }
        }
    }

    private static func outgoing(_ db: Database, chat: String, sent: UInt64, status: String) throws -> String {
        try MessageStore.insert(db, .init(conversationId: chat, type: "outgoing", body: "out", sentAt: sent, source: nil,
            sourceDevice: 1, serverGuid: nil, serverTimestamp: nil, unidentified: false,
            extra: ["sendStateByConversationId": [chat:["status":status]]]))
    }

    private static func status(_ db: Database, id: String, chat: String) throws -> String? {
        let raw = try String.fetchOne(db, sql: "SELECT json FROM messages WHERE id = ?", arguments: [id]) ?? "{}"
        let states = try MessageStore.jsonObject(raw)["sendStateByConversationId"] as? [String:[String:Any]]
        return states?[chat]?["status"] as? String
    }

    /// Generated in a temporary file by the pinned Desktop runner. The SQLCipher
    /// replay below separately covers the persistence adapters.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["SEREIN_DESKTOP_HISTORIES"] != nil,
                   "Generated by Tools/verify-system.sh"))
    func randomizedDesktopHistories() throws {
        struct Event: Decodable {
            let i, x, y: Int
            let op: String
            let state: [Int]
        }
        struct Replica {
            var version: UInt32 = 1
            var seconds: UInt32?
            var blocked = false, sharing = false, refresh = false, offline = false
            var key = 0
            var observation: [Int] {
                [Int(version), Int(seconds ?? 0), blocked ? 1 : 0, sharing ? 1 : 0,
                 key, refresh ? 1 : 0, offline ? 1 : 0]
            }
        }
        let path = try #require(ProcessInfo.processInfo.environment["SEREIN_DESKTOP_HISTORIES"])
        let traces = try JSONDecoder().decode([[Event]].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        try #require(traces.count == 2048 && traces.allSatisfy { $0.count == 24 })
        for (seed, trace) in traces.enumerated() {
            var peers = Array(repeating: Replica(), count: 3)
            for (n,e) in trace.enumerated() {
                var p = peers[e.i]
                try #require(p.offline == (e.op == "up"))
                switch e.op {
                case "down": p.offline = true
                case "up": p.offline = false
                case "local", "timer":
                    let result = e.op == "local"
                        ? Transitions.localTimer(version: p.version, seconds: p.seconds, duration: UInt32(e.x))
                        : Transitions.remoteTimer(version: p.version, seconds: p.seconds, incoming: UInt32(e.y),
                                                  duration: UInt32(e.x), explicitUpdate: true)
                    p.version = result.version
                    p.seconds = result.seconds
                case "request":
                    let change = Transitions.response(try #require(MessageRequestResponse(rawValue: e.x)))
                    p.blocked = change.blocked ?? p.blocked
                    p.sharing = change.sharing ?? p.sharing
                case "identity":
                    let action = Transitions.identity(first: e.y == 1, known: p.key != 0,
                                                      supplied: true, same: p.key == e.x, aci: true)
                    p.refresh = action == .refresh
                    if action == .install { p.key = e.x }
                default: throw CocoaError(.fileReadCorruptFile)
                }
                peers[e.i] = p
                let actual = peers.flatMap(\.observation)
                try #require(actual == e.state, "Desktop seed \(seed + 1) step \(n) \(e.op)")
            }
        }
    }

    @Test func threeDeviceReplay() throws {
        let schedules = try fixture().schedules
        try #require(schedules.count == 12 && schedules.allSatisfy { $0.count == 20 })
        let root = try TemporaryFile(Data())
        defer { root.remove() }
        for (seed,steps) in schedules.enumerated() {
            let peer = UUID().uuidString.lowercased(), account = LinkAndSyncUnitTests.account()
            let paths = (0..<3).map { root.url.deletingLastPathComponent().appendingPathComponent("\(seed)-\($0).sqlite") }
            let keys = paths.map { _ in SignalCrypto.randomBytes(32) }
            var stores: [SignalDatabase] = []
            var chats: [String] = [], messages: [String] = []
            for i in paths.indices {
                let store = try SignalDatabase(url: paths[i], key: keys[i])
                stores.append(store)
                try store.pool.write { db in
                    var device = account
                    device.deviceId = UInt32(i+1)
                    try device.save(db)
                    let chat = try MessageStore.privateConversation(db, serviceId: peer)
                    chats.append(chat)
                    messages.append(try Self.outgoing(db, chat: chat, sent: 1, status: "Sent"))
                }
            }
            var offline = Set<Int>()
            for (number,event) in steps.enumerated() {
                let i = event.index, chat = chats[i], stamp = UInt64(1000 + number)
                if event.op == "down" {
                    offline.insert(i)
                } else if event.op == "up" {
                    try #require(offline.remove(i) != nil)
                    try stores[i].pool.close()
                    stores[i] = try SignalDatabase(url: paths[i], key: keys[i])
                } else {
                    try #require(!offline.contains(i))
                    try stores[i].pool.write { db throws -> Void in
                        switch event.op {
                        case "local":
                            _ = try ConversationState.setLocalTimer(db, conversationId: chat, seconds: UInt32(event.x), ourAci: account.aci, timestamp: stamp)
                        case "timer":
                            try ConversationState.applyIncomingTimer(db, conversationId: chat, seconds: UInt32(event.x),
                                version: UInt32(event.y), from: account.aci, sentAt: stamp, isGroup: false, isUpdate: true)
                        case "request":
                            try ConversationState.applyResponse(db, conversationId: chat, try #require(MessageRequestResponse(rawValue: event.x)), ourAci: account.aci)
                        case "receipt":
                            _ = try MessageStore.applyReceipt(db, kind: event.x == 1 ? .read : .delivery, from: peer,
                                timestamps: [1], includeMessages: true, includeStories: false)
                        default: throw CocoaError(.fileReadCorruptFile)
                        }
                    }
                }
                for replica in stores.indices {
                    let chatID = chats[replica], id = messages[replica]
                    let actual = try stores[replica].pool.read { db throws -> [Int] in
                        let timer = try ConversationState.timer(db, conversationId: chatID)
                        let blocked = try BlockedList.contains(db, contact: peer)
                        let share = try MessageSender.mayShareProfile(db, peer: peer)
                        let status = try Self.status(db, id: id, chat: chatID) ?? ""
                        return [Int(timer.version), Int(timer.seconds ?? 0), blocked ? 1 : 0, share ? 1 : 0,
                                ["Sent","Delivered","Read"].firstIndex(of: status) ?? -1]
                    }
                    try #require(actual == event.states[replica], "schedule \(seed), event \(number), device \(replica)")
                }
            }
            for store in stores { try store.pool.close() }
        }
    }
}
