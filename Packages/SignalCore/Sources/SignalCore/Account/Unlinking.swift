// What is left of an account once the server refuses this device: it was unlinked from the phone
// (or too long unused). Port of background.preload.ts unlinkAndDisconnect and Server.node.ts
// removeAllConfiguration: the device's keys, sessions, queued work and credentials go; chats,
// messages and the user's own settings stay for when it is linked again.
//
// `uuid_id` stays while `password` goes, so a device that was linked and is not any more is one
// with the first and without the second (upstream: Registration.everDone and not isDone).

import Foundation
import GRDB

public enum Unlinking {
    /// STORAGE_KEYS_TO_PRESERVE_AFTER_UNLINK (ts/types/StorageKeys.std.ts).
    static let preservedItems: Set<String> = [
        // UI & user-setting-related keys
        "always-relay-calls", "audio-notification", "audioMessage", "auto-download-update", "autoConvertEmoji", "badge-count-muted-conversations",
        "call-ringtone-notification", "existingOnboardingStoryMessageIds", "hasCompletedSafetyNumberOnboarding", "hasCompletedUsernameLinkOnboarding",
        "hide-menu-bar", "incoming-call-notification", "navTabsCollapsed", "notification-draw-attention", "notification-setting", "pinnedConversationIds",
        "preferred-audio-input-device", "preferred-audio-output-device", "preferred-video-input-device", "preferredLeftPaneWidth",
        "preferredReactionEmoji", "reaction-notification", "sent-media-quality", "showStickerPickerHint", "showStickersIntroduction",
        "emojiSkinToneDefault", "textFormatting", "unreadCountBadgeType", "zoomFactor",
        // Bookkeeping keys
        MediaClock.key, // The messages and their expiration decisions survive unlink.
        "attachmentMigration_lastProcessedIndex", "attachmentMigration_isComplete", "blockedMessageMigrationVersion", "chromiumRegistrationDoneEver",
        "version", "number_id", "uuid_id", "pni",
        // Items required for local backups
        "accountEntropyPool", "backupKeyViewedHash", "backupMediaRootKey", "lastLocalBackup", "localBackupFolder",
        // Items included in local backups
        "profileKey", "avatarUrl", "usernameLinkColor", "androidSpecificSettings", "subscriberId", "subscriberCurrencyCode",
        "auto-download-attachment-primary", "phoneNumberSharingMode", "phoneNumberDiscoverability", "preferContactAvatars", "universalExpireTimer",
        "displayBadgesOnProfile", "keepMutedChatsArchived", "notifyForCallsIfMuted", "notifyForMentionsIfMuted", "notifyForRepliesIfMuted",
        "notifyWhenContactJoins", "showUnreadReminders", "hasSetMyStoriesPrivacy", "hasViewedOnboardingStory", "hasKeyTransparencyDisabled",
        "hasStoriesDisabled", "sealedSenderIndicators", "storyViewReceiptsEnabled", "hasCompletedUsernameOnboarding",
        "hasSeenGroupStoryEducationSheet", "hasSeenAdminDeleteEducationDialog", "callsUseLessDataSetting", "optimizeOnDeviceStorage",
        "allowSealedSenderFromAnyone", "pinReminders", "screenLockTimeoutMinutes", "defaultWallpaperPreset", "defaultWallpaperPhotoPointer",
        "defaultDimWallpaperInDarkMode", "defaultAutoBubbleColor", "restoredBackupFirstAppVersion",
        // Serein's own: the messages' order (upstream counts on from the newest message), and who
        // is blocked. Upstream keeps the blocked lists on a primary only; here nobody is unblocked
        // until the first storage sync says so.
        "receivedAtCounter", "blocked", "blocked-uuids", "blocked-groups",
    ]

    static let clearedTables = [
        "attachment_backup_jobs", "attachment_downloads", "backup_cdn_object_metadata", "groupSendCombinedEndorsement", "groupSendMemberEndorsement",
        "jobs", "key_transparency_account_data", "kyberPreKeys", "preKeys", "senderKeys", "sendLogMessageIds", "sendLogPayloads", "sendLogRecipients",
        "sessions", "signedPreKeys", "syncTasks", "unprocessed",
    ]

    /// The account this database belongs to, linked or not any more.
    static func previousAci(_ db: Database) throws -> String? {
        guard let id = try Items.get(db, "uuid_id", as: String.self) else { return nil }
        return String(id.split(separator: ".").first ?? "")
    }

    /// Was linked, and is not any more.
    public static func isUnlinked(_ db: Database) throws -> Bool {
        try previousAci(db) != nil && Items.get(db, "password", as: String.self) == nil
    }

    /// `removeAllConfiguration`, with the username unlinkAndDisconnect takes from our own chat.
    static func removeAllConfiguration(_ db: Database) throws {
        for table in clearedTables { try db.execute(sql: "DELETE FROM \(table)") }
        for id in try String.fetchAll(db, sql: "SELECT id FROM items") where !preservedItems.contains(id) { try Items.remove(db, id) }
        try db.execute(sql: "UPDATE storyDistributions SET senderKeyInfoJson = NULL")
        try db.execute(sql: """
            UPDATE conversations SET expireTimerVersion = 1,
              json = json_remove(json, '$.senderKeyInfo', '$.storageID', '$.needsStorageServiceSync', '$.pendingStorageTrust', '$.storageUnknownFields', '$.expireTimerVersion')
            """)
        if let aci = try previousAci(db) {
            try db.execute(sql: "UPDATE conversations SET json = json_remove(json, '$.username') WHERE serviceId = ? AND type = 'private'", arguments: [aci])
        }
    }

    /// Linking again to the account whose chats are here (`isRelinkingToSameAccount`): nothing of
    /// the old device stays. Our own identity key is the phone's, which may have a new one.
    static func prepareRelink(_ db: Database) throws {
        let ours = [try previousAci(db), try Items.get(db, "pni", as: String.self)].compactMap { $0 }
        try removeAllConfiguration(db)
        for id in ours { try db.execute(sql: "DELETE FROM identityKeys WHERE id = ?", arguments: [id]) }
        try Items.remove(db, "pni")
    }
}
