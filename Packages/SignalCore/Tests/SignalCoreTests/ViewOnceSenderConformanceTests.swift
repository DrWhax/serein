// Compare the outgoing projections in Verification/Media/Media/ViewOnceSend.lean
// with production draft processing and cleanup of a stored sender copy.
import Foundation
import GRDB
import LibSignalClient
import Testing
@testable import SignalCore

@Suite(.serialized, .enabled(if: MediaOracle.available, "build the oracle: Tools/verify-media.sh"))
struct ViewOnceSenderConformanceTests {
    private func check(_ cases: [(String, String)], count: Int) throws {
        let answers = try MediaOracle.call("outgoing", cases.map(\.0))
        try #require(cases.count == count && answers.count == cases.count)
        for i in cases.indices where answers[i] != cases[i].1 {
            Issue.record("disagree \(cases[i].0): model \(answers[i]) | Swift \(cases[i].1)")
            return
        }
    }

    @Test func outgoingDrafts() throws {
        let kinds = [("image", "image/jpeg"), ("video", "video/mp4"), ("other", "application/pdf")]
        let ranges = [MessageBodyRange(start: 0, length: 1, kind: .style(1))]
        let preview = LinkPreviewDraft(url: "https://example.org/", title: "title", description: nil,
                                       date: nil, image: nil)
        var cases: [(String, String)] = []
        let lists = [[]] + kinds.map { [$0] } + kinds.flatMap { a in kinds.map { [a, $0] } }
        for files in lists {
            let outgoing = files.map { OutgoingAttachment(data: Data([1]), contentType: $0.1, fileName: "file") }
            for once in [false, true] {
                for quoted in [false, true] {
                    let line = (["draft", once ? "1" : "0", quoted ? "1" : "0"] + files.map(\.0)).joined(separator: " ")
                    do {
                        let result = try Messenger.viewOnceDraft(once, body: "caption", bodyRanges: ranges,
                            preview: preview, quoting: quoted ? "message" : nil, attachments: outgoing)
                        let blank = result.0.isEmpty && result.1.isEmpty && result.2 == nil
                        let unchanged = result.0 == "caption" && result.1 == ranges && result.2 == preview
                        cases.append((line, blank ? "blank" : unchanged ? "keep" : "partial"))
                    } catch ViewOnceSendError.ineligible { cases.append((line, "refuse")) }
                }
            }
        }
        try check(cases, count: 52)
    }

    @Test func senderCopyRetention() async throws {
        let cases = try await QueueRig.withDatabase { database in
            let account = Account(aci: UUID().uuidString.lowercased(), pni: nil, number: "+14155550100",
                deviceId: 2, password: "pw", deviceName: "rig", aciIdentity: .generate(), pniIdentity: nil,
                aciRegistrationId: 1, pniRegistrationId: nil, profileKey: nil, masterKey: nil,
                accountEntropyPool: nil, readReceipts: false)
            let socket = SocketManager(net: Net(env: .staging, userAgent: "SignalSafe-Tests", buildVariant: .production))
            let messenger = Messenger(account: account, database: database, socket: socket, trustRoots: [],
                                      jobs: JobQueue(database: database))
            let chats = try await database.pool.write { db in
                try (0..<3).map { _ in try MessageStore.privateConversation(db, serviceId: UUID().uuidString.lowercased()) }
            }
            let statuses: [SendStatus] = [.pending, .failed, .sent, .delivered, .read, .viewed]
            var lists: [[SendStatus]] = [[]]
            for length in 1...3 {
                lists += lists.filter { $0.count == length - 1 }.flatMap { state in statuses.map { state + [$0] } }
            }
            var observations: [(String, String)] = []
            for states in lists {
                let byRecipient = Dictionary(uniqueKeysWithValues: zip(chats, states).map { ($0, ["status": $1.rawValue]) })
                for once in [false, true] {
                    for already in [false, true] {
                        let id = try await database.pool.write { db in
                            let timestamp = TestClock.next()
                            let id = try MessageStore.insert(db, .init(conversationId: chats[0], type: "outgoing",
                                body: "body", sentAt: timestamp, source: account.aci, sourceDevice: 2,
                                serverGuid: nil, serverTimestamp: nil, unidentified: false,
                                extra: ["isViewOnce": once, "sendStateByConversationId": byRecipient]))
                            var a = MessageAttachment(contentType: "image/png", size: 3)
                            a.path = "file-\(id)"
                            a.localKey = "local"
                            try MessageAttachments.upsert(db, .init(messageId: id, type: .attachment, order: 0),
                                conversationId: chats[0], sentAt: Int64(timestamp), receivedAt: Int64(timestamp),
                                messageType: "outgoing", a)
                            if already { try MessageModifiers.erase(db, id) }
                            return id
                        }
                        try await messenger.eraseSentViewOnce(id)
                        let result = try await database.pool.read { db in
                            let row = try #require(try Row.fetchOne(db, sql: "SELECT body, json FROM messages WHERE id = ?", arguments: [id]))
                            let json = try MessageStore.jsonObject(row["json"])
                            let erased = json["isErased"] as? Bool == true
                            let body: String? = row["body"]
                            let attachments = try MessageAttachments.fetch(db, messageId: id)
                            #expect(body == (erased ? nil : "body"))
                            #expect(attachments.count == (erased ? 0 : 1))
                            return erased ? "erased" : "kept"
                        }
                        let line = (["erase", once ? "1" : "0", already ? "1" : "0"] + states.map(\.rawValue)).joined(separator: " ")
                        observations.append((line, result))
                    }
                }
            }
            return observations
        }
        try check(cases, count: 1036)
    }
}
