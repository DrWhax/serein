import AppKit
import Testing
@testable import SignalSafeSystem

@MainActor
@Suite struct SignalSafeSystemTests {
    @Test func displaySleepIsBlockedOnlyWhileEnabled() {
        let service = PreventDisplaySleepService()
        #expect(!service.isEnabled)
        service.setEnabled(true)
        service.setEnabled(true)        // idempotent
        #expect(service.isEnabled)
        service.setEnabled(false)
        #expect(!service.isEnabled)
    }

    @Test func contentProtectionHidesWindowsFromCapture() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let controller = ContentProtectionController(enabled: true)
        controller.apply(to: window)
        #expect(window.sharingType == .none)
        controller.setEnabled(false)
        controller.apply(to: window)
        #expect(window.sharingType == .readOnly)
    }
}

import SignalCore
import SignalI18n

private let notificationOracle = ProcessInfo.processInfo.environment["SEREIN_SYSTEM_ORACLE"] ??
    URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("../../../../Verification/System/.lake/build/bin/oracle").standardized.path

@MainActor
@Suite struct NotificationContentTests {
    let i18n = Localizer(locale: "en")
    func pending(group: String? = nil, expiring: Bool = false, story: String? = nil) -> PendingNotification {
        PendingNotification(kind: .message, conversationId: "c", messageId: "m", storyId: story, senderName: "Alice", groupTitle: group,
                            body: "hello there", isExpiringMessage: expiring, sentAt: 1)
    }

    @Test func modes() throws {
        #expect(NotificationContent.content(pending(), setting: .off, i18n: i18n) == nil)
        let full = try #require(NotificationContent.content(pending(), setting: .message, i18n: i18n))
        #expect(full.title == "Alice" && full.body == "hello there")
        let name = try #require(NotificationContent.content(pending(), setting: .name, i18n: i18n))
        #expect(name.title == "Alice" && name.body == i18n("icu:newMessage"))
        let count = try #require(NotificationContent.content(pending(), setting: .count, i18n: i18n))
        #expect(count.title == "Serein" && count.body == i18n("icu:newMessage"))
        let group = try #require(NotificationContent.content(pending(group: "Book club"), setting: .message, i18n: i18n))
        #expect(group.title == i18n("icu:notificationSenderInGroup", ["sender": .string("Alice"), "group": .string("Book club")]))
        #expect(group.title.contains("Alice") && group.title.contains("Book club"))
        let hidden = try #require(NotificationContent.content(pending(expiring: true), setting: .message, i18n: i18n, hideExpiringMessageBody: true))
        #expect(hidden.body == i18n("icu:newMessage"))
    }

    @Test func queuedNotificationWithoutPermissionDoesNothing() {
        let n = SystemNotifications(i18n: i18n, center: nil)
        n.add(pending(), settings: NotificationSettings(), valid: { true })
        n.flush()
        #expect(!n.isEnabled)
        n.setBadgeCount(3)
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: notificationOracle),
                   "build the oracle: Tools/verify-system.sh"))
    func notificationDisclosureHistory() throws {
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: notificationOracle)
        process.arguments = ["incoming"]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        let cases = (0..<128).map { "notice \($0)\n" }.joined()
        try input.fileHandleForWriting.write(contentsOf: Data(cases.utf8))
        try input.fileHandleForWriting.close()
        let bytes = try output.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        let expected = String(decoding: bytes, as: UTF8.self).split(separator: "\n")
        try #require(process.terminationStatus == 0 && expected.count == 128)
        final class Policy { var current = true }
        for mask in 0..<128 {
            let setting: NotificationSetting = [.off,.count,.name,.message][mask % 4]
            let item = pending(expiring: mask & 4 != 0, story: mask & 16 == 0 ? nil : "story")
            let rendered = NotificationContent.content(item, setting: setting, i18n: i18n,
                                                       hideExpiringMessageBody: mask & 8 != 0)
            let policy = Policy()
            let notifications = SystemNotifications(i18n: i18n, center: nil)
            var settings = NotificationSettings()
            settings.setting = setting
            let destination = NotificationClick(conversationId: item.conversationId,
                                                messageId: item.messageId, storyId: item.storyId)
            let prior = NotificationClick(conversationId: "old", messageId: "old", storyId: nil)
            var opened: NotificationClick?, second: NotificationClick?
            if let rendered {
                notifications.add(item, settings: settings, valid: { policy.current })
                notifications.post(title: "old", body: "old", sound: nil, click: prior)
                let old = try #require(notifications.lastShown?.id)
                notifications.post(title: rendered.title, body: rendered.body, sound: nil, click: destination)
                let id = try #require(notifications.lastShown?.id)
                policy.current = mask & 64 == 0
                opened = notifications.takeClick(mask & 32 != 0 ? old : id)
                second = notifications.takeClick(id)
                #expect(notifications.takeClick(id) == nil)
                if let opened { #expect(opened == destination) }
                if let second { #expect(second == destination) }
            }
            let title = rendered?.title.contains("Alice") == true
            let body = rendered?.body.contains("hello there") == true
            let result = "\(rendered != nil) \(title) \(body) \(opened != nil) \(second != nil)"
            try #require(result == expected[mask], "notice \(mask)")
        }
    }

    @Test func notificationRetirement() async throws {
        let n = SystemNotifications(i18n: i18n, center: nil)
        let destination = NotificationClick(conversationId: "c", messageId: "m", storyId: nil)
        final class Policy { var current = true }
        let policy = Policy()
        func submit(_ updates: AsyncThrowingStream<Bool, Error>? = nil) throws -> String {
            n.add(pending(), settings: NotificationSettings(), valid: { policy.current }, updates: updates)
            n.post(title: "name", body: "message", sound: nil, click: destination)
            return try #require(n.lastShown?.id)
        }
        let first = try submit(), next = try submit()
        #expect(!n.accepts(first))
        #expect(n.takeClick(first) == nil)
        #expect(n.takeClick(next) == destination)
        #expect(n.takeClick(next) == nil)
        let revoked = try submit()
        policy.current = false
        #expect(n.takeClick(revoked) == nil)
        policy.current = true
        #expect(!n.accepts(revoked))
        let (updates, producer) = AsyncThrowingStream<Bool, Error>.makeStream()
        let observed = try submit(updates)
        producer.yield(false)
        let deadline = ContinuousClock.now + .seconds(3)
        while n.lastShown != nil && ContinuousClock.now < deadline { await Task.yield() }
        #expect(!n.accepts(observed))
        let disabled = try submit()
        n.disable()
        #expect(n.takeClick(disabled) == nil)
    }
}

@Suite struct CrashReportsTests {
    @Test func findsSummarisesAndErases() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("crash-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let header = #"{"app_name":"SignalSafe","timestamp":"2026-11-06 10:00:00.00 +0100","app_version":"0.1.0","bug_type":"309","name":"SignalSafe"}"#
        let body = #"{"exception":{"type":"EXC_BREAKPOINT","signal":"SIGTRAP"},"faultingThread":0,"threads":[{"triggered":true,"frames":[{"imageOffset":4096,"symbol":"main","imageIndex":0}]}],"usedImages":[{"name":"SignalSafe"}],"osVersion":{"train":"macOS 27.0","build":"26A425"}}"#
        try Data((header + "\n" + body).utf8).write(to: dir.appendingPathComponent("SignalSafe-2026-11-06-100000.ips"))
        try Data("x".utf8).write(to: dir.appendingPathComponent("Other-2026-11-06-100000.ips"))
        let defaults = try #require(UserDefaults(suiteName: "crash-tests-\(UUID())"))
        let reports = CrashReports(directory: dir, processName: "SignalSafe", defaults: defaults)
        #expect(reports.count == 1)
        let summaries = reports.writeToLog()
        #expect(summaries.first?.exceptionType == "EXC_BREAKPOINT" && summaries.first?.frames == ["SignalSafe + 4096 (main)"])
        #expect(summaries.first?.logText.contains("macOS 27.0") == true)
        #expect(reports.count == 0)
    }
}
