// A timeline message's actions (upstream TimelineMessage's PropsActions and the
// conversations duck): react, reply (the composer's quote), copy, select mode, delete (for me
// / for everyone, DeleteMessagesModal), pin / unpin (PinMessageDialog), and the message
// details panel. The work is SignalCore's Messenger; this is the state and the glue.

import Foundation
import MediaXPCInterface
import SignalCore
import SignalUI

/// An open DeleteMessagesModal.
struct DeleteMessagesRequest {
    var conversationId: String
    var messageIds: [String]
    var canDeleteForEveryone: Bool
    var needsAdminDelete: Bool
    var isDeletingOwnMessages: Bool
}

/// An open PinMessageDialog.
struct PinMessageRequest {
    var messageId: String
    var isDisappearing: Bool
    var hasMaxPinnedMessages: Bool
}

@MainActor extension SignalSession {
    /// `reactToMessage`: adds, changes or (`remove`) takes back our reaction.
    func react(_ messageId: String, emoji: String, remove: Bool) {
        guard let session = signalSession else { return }
        Task {
            do { try await session.messenger.react(to: messageId, emoji: emoji, remove: remove) } catch { Self.trace("react failed: \(error)") }
        }
    }

    /// `setQuoteByMessageId`: the composer quotes the message (sent with the next message).
    func reply(to messageId: String) {
        selectedMessageIds = nil
        setQuote(messageId)
    }

    /// Open the author's chat only if we're still looking at the group when the read finishes.
    func replyDirectly(to message: TimelineMessage, author: ContactInfo, groupTitle: String) {
        guard author.supportsPrivateReplies else { toast = .privateReplyNotSupported; return }
        guard let db = clientDatabase, let aci = message.author else { return }
        Task {
            guard let chat = try? await db.pool.read({ try ConversationQueries.conversation($0, id: author.conversationId) }),
                  chat.kind == .private, chat.serviceId == aci, selectedConversationId == message.conversationId,
                  messages.contains(where: { $0.id == message.id && !$0.isDeleted }) else { return }
            var quote = TimelineQuote(composing: message, author: aci)
            quote.groupTitle = groupTitle
            quote.groupConversationId = message.conversationId
            opened = chat
            stopComposing()
            selectedConversationId = chat.id
            draftViewOnce = false
            reply(to: message.id)
            detachedQuote = quote
        }
    }

    /// `copyMessageText`
    func copyText(_ messageId: String) {
        guard let m = messages.first(where: { $0.id == messageId }), !m.body.isEmpty else { return }
        DesktopDisplay.copy(m.body)
    }

    /// `toggleSelectMessage`: enters select mode with the message, or toggles it (shift: the
    /// range from the last selected message).
    func toggleSelect(_ messageId: String, shift: Bool = false, selected: Bool) {
        var ids = selectedMessageIds ?? []
        if shift, let anchor = ids.last, let a = messages.firstIndex(where: { $0.id == anchor }), let b = messages.firstIndex(where: { $0.id == messageId }) {
            for m in messages[min(a, b)...max(a, b)] where m.notice == nil && !ids.contains(m.id) { ids.append(m.id) }
        } else if selected {
            if !ids.contains(messageId) { ids.append(messageId) }
        } else {
            ids.removeAll { $0 == messageId }
        }
        let order = Dictionary(messages.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        selectedMessageIds = ids.sorted { (order[$0] ?? 0) < (order[$1] ?? 0) }
    }

    func exitSelectMode() { selectedMessageIds = nil }

    /// `toggleDeleteMessagesModal`: opens the delete dialog (whether "for everyone" is offered
    /// comes from SignalCore's rules).
    func requestDelete(_ messageIds: [String]) {
        guard let session = signalSession, let conversationId = selectedConversationId, !messageIds.isEmpty else { return }
        Task {
            let check = (try? await session.messenger.canDeleteForEveryone(messageIds)) ?? (canDeleteForEveryone: false, needsAdminDelete: false, isDeletingOwnMessages: false)
            deleteRequest = DeleteMessagesRequest(conversationId: conversationId, messageIds: messageIds, canDeleteForEveryone: check.canDeleteForEveryone,
                                                  needsAdminDelete: check.needsAdminDelete, isDeletingOwnMessages: check.isDeletingOwnMessages)
        }
    }

    /// Deletes messages outside the timeline's dialog (a story's replies), then `done`.
    func deleteMessages(_ ids: [String], forEveryone: Bool, done: @escaping @MainActor () -> Void) {
        guard let session = signalSession else { return }
        Task {
            do {
                if forEveryone { for id in ids { try await session.messenger.deleteForEveryone(id) } } else { try await session.messenger.deleteForMe(ids) }
            } catch {
                Self.trace("delete failed: \(error)")
            }
            done()
        }
    }

    func deleteForMe(_ r: DeleteMessagesRequest) {
        deleteRequest = nil
        selectedMessageIds = nil
        guard let session = signalSession else { return }
        Task {
            do { try await session.messenger.deleteForMe(r.messageIds) } catch { Self.trace("delete for me failed: \(error)") }
        }
    }

    func deleteForEveryone(_ r: DeleteMessagesRequest) {
        deleteRequest = nil
        selectedMessageIds = nil
        guard let session = signalSession else { return }
        Task {
            for id in r.messageIds {
                do { try await session.messenger.deleteForEveryone(id) } catch { Self.trace("delete for everyone failed: \(error)") }
            }
        }
    }

    /// `showPinMessageDialog`
    func requestPin(_ messageId: String) {
        guard let m = messages.first(where: { $0.id == messageId }) else { return }
        let pinned = messages.filter(\.isPinned).count
        pinRequest = PinMessageRequest(messageId: messageId, isDisappearing: (m.expireTimer ?? 0) > 0, hasMaxPinnedMessages: pinned >= 3)
    }

    func pin(_ messageId: String, durationSeconds: Int?) {
        pinRequest = nil
        guard let session = signalSession else { return }
        Task {
            do { try await session.messenger.pin(messageId, durationSeconds: durationSeconds.map(UInt32.init)) } catch { Self.trace("pin failed: \(error)") }
        }
    }

    /// `onPinnedMessageRemove`
    func unpin(_ messageId: String) {
        guard let session = signalSession else { return }
        Task {
            do { try await session.messenger.unpin(messageId) } catch { Self.trace("unpin failed: \(error)") }
        }
    }

    /// How many times the disappearing-message pin warning was shown.
    var pinWarningSeenCount: Int {
        get { UserDefaults.standard.integer(forKey: "pinDisappearingMessageWarningSeen") }
        set { UserDefaults.standard.set(newValue, forKey: "pinDisappearingMessageWarningSeen") }
    }

    /// The message-details panel's delivery data, live while it is open.
    func observeMessageDetail() {
        messageDetailTask?.cancel()
        messageDetail = nil
        guard let id = messageDetailId, let db = clientDatabase else { return }
        messageDetailTask = Task { [weak self] in
            do {
                for try await d in db.deliveryDetailUpdates(messageId: id) { self?.messageDetail = d }
            } catch {}
        }
    }

    // MARK: pinned messages (PinnedMessagesBar)

    func observePins() {
        pinsTask?.cancel()
        pins = []
        currentPinIndex = nil
        guard let id = selectedConversationId, let db = clientDatabase else { return }
        pinsTask = Task { [weak self] in
            do {
                for try await p in db.pinnedMessagesUpdates(conversationId: id) {
                    guard let self else { return }
                    self.pins = p
                    if let i = self.currentPinIndex, i >= p.count { self.currentPinIndex = p.isEmpty ? nil : p.count - 1 }
                }
            } catch {}
        }
    }

    /// The bar's pins: sender and a preview of each pinned message.
    func pinItems(you: String) -> [Pin] {
        pins.map { p in
            var m = PinMessage(id: p.messageId)
            if !p.body.isEmpty { m.text = (p.body, []) }
            m.pollQuestion = p.pollQuestion
            m.viewOnceMedia = p.isViewOnce
            switch p.content {
            case .sticker: m.sticker = true
            case .photo: m.attachment = .image(p.attachment.flatMap { image(for: $0) })
            case .video: m.attachment = .video(p.attachment.flatMap { posterImage(for: $0) })
            case .gif: m.attachment = .gif
            case .voiceMessage: m.attachment = .voiceMessage
            case .audio, .file: m.attachment = .file(p.attachment?.fileName)
            case .text: break
            }
            let sender = p.outgoing ? you : contactTitle(p.author)
            return Pin(id: p.pinId, senderTitle: sender, message: m)
        }
    }

    /// Scrolls the timeline to a message (a pin's, a quote's) when it is loaded.
    func goToMessage(_ messageId: String) {
        guard messages.contains(where: { $0.id == messageId }) else { return Self.trace("go to message: not in the loaded timeline") }
        scrollToMessageId = messageId
        scrollCounter += 1
    }

    // MARK: the Fun picker (emoji and stickers)

    /// Recently used emoji, newest first (upstream's emoji usage, kept on this device).
    var recentEmojis: [String] {
        get { UserDefaults.standard.stringArray(forKey: "recentEmojis") ?? [] }
        set { UserDefaults.standard.set(Array(newValue.prefix(32)), forKey: "recentEmojis") }
    }

    /// The default emoji skin tone (upstream's `skinTone` item, kept on this device); nil until
    /// the user chooses one (the emoji panel asks the first time).
    var emojiSkinTone: EmojiSkinTone? {
        get { UserDefaults.standard.string(forKey: "emojiSkinTone").flatMap(EmojiSkinTone.init(rawValue:)) }
        set { UserDefaults.standard.set(newValue?.rawValue, forKey: "emojiSkinTone") }
    }

    /// Inserts an emoji into the draft at the caret (its end without a composer) and remembers it.
    func insertEmoji(_ emoji: String) {
        if !composer.insert(emoji) { draft += emoji }
        recordEmojiUse(emoji)
    }

    /// `onUseEmoji`: the emoji goes to the front of the recents.
    func recordEmojiUse(_ emoji: String) {
        var recent = recentEmojis
        recent.removeAll { $0 == emoji }
        recent.insert(emoji, at: 0)
        recentEmojis = recent
    }

    /// The sticker manager's state and the composer's remote-config flags (sticker favourites,
    /// sharing a contact), live.
    func observeStickers() {
        guard stickersTask == nil, let db = clientDatabase else { return }
        recentGifsTask = Task { [weak self] in
            do { for try await gifs in db.recentGifUpdates() { self?.recentGifs = gifs } } catch {}
        }
        preferredReactionsTask = Task { [weak self] in
            do { for try await emoji in db.preferredReactionUpdates() { self?.preferredReactions = emoji.isEmpty ? ReactionEmoji.defaultPreferred : emoji } } catch {}
        }
        let version = Self.desktopVersion
        stickersTask = Task { [weak self] in
            do {
                for try await o in db.observe({ db in
                    StickerObservation(state: try Stickers.managerState(db),
                                       favorites: try RemoteConfig.isFeatureEnabled(db, prodKey: "desktop.stickerFavorites.prod", version: version),
                                       privateReply: try RemoteConfig.isFeatureEnabled(db, prodKey: "desktop.privateReply.send.prod", version: version),
                                       hidePacks: try RemoteConfig.isFeatureEnabled(db, prodKey: "desktop.stickerPackHiding.prod", version: version),
                                       shareContact: try RemoteConfig.isFeatureEnabled(db, prodKey: "desktop.shareContact.prod", version: version),
                                       terminateGroup: try RemoteConfig.isFeatureEnabled(db, prodKey: "desktop.groupTerminate.send.prod", version: version),
                                       groupSuperRemove: try RemoteConfig.isFeatureEnabled(db, prodKey: "desktop.groupSuperRemove.send.prod", version: version),
                                       remoteMute: try RemoteConfig.isFeatureEnabled(db, prodKey: "desktop.remoteMute.send.prod", version: version),
                                       groupSizeRecommended: try RemoteConfig.int(db, "global.groupsv2.maxGroupSize"),
                                       groupSizeHard: try RemoteConfig.int(db, "global.groupsv2.groupSizeHardLimit"))
                }) {
                    self?.stickerPacks = o.state.installed
                    self?.stickerState = o.state
                    self?.favoriteStickersEnabled = o.favorites
                    self?.shareContactEnabled = o.shareContact
                    self?.privateReplySendEnabled = o.privateReply
                    self?.hidingStickerPacksEnabled = o.hidePacks
                    self?.terminateGroupEnabled = o.terminateGroup
                    self?.groupSuperRemoveEnabled = o.groupSuperRemove
                    self?.remoteMuteSendEnabled = o.remoteMute
                    let limits = GroupAddition.limits(recommended: o.groupSizeRecommended, hard: o.groupSizeHard)
                    self?.groupSizeRecommendedLimit = limits.recommended
                    self?.groupSizeHardLimit = limits.hard
                }
            } catch {}
        }
    }

    /// The installed packs as the sticker panel's, without images: the panel reads them with
    /// `stickerImage` per cell as it scrolls into view (`FunPanelStickers.loadingImages`).
    var funStickerPacks: [FunStickerPack] {
        stickerPacks.map { p in
            FunStickerPack(id: p.id, title: p.title, cover: nil, coverStickerId: p.coverStickerId,
                           stickers: p.stickers.map { FunStickerItem(id: $0.id, packId: p.id, image: nil, emoji: $0.emoji) })
        }
    }

    /// The media editor's sticker panel (it adds the time stickers and takes the selection).
    var mediaEditorStickers: FunPanelStickers {
        FunPanelStickers(packs: funStickerPacks, favorites: stickerState?.favorites.map(funSticker) ?? [],
                         recents: stickerState?.recents.map(funSticker) ?? [], isFavoriteStickersEnabled: favoriteStickersEnabled,
                         onMarkStickerAsFavorite: { sticker, favorite in
                             self.setStickerFavorite(packId: sticker.packId, stickerId: sticker.id, favorite)
                         }, onShowFavoritesHint: { self.toast = .stickerFavoritesHint })
            .loadingImages { self.stickerImage(packId: $0, stickerId: $1) }
    }

    /// A picker item for a sticker (its first frame is loaded by the panel's cell).
    func funSticker(_ s: StickerSummary) -> FunStickerItem {
        FunStickerItem(id: s.id, packId: s.packId, image: nil, emoji: s.emoji)
    }

    /// A pack as the sticker manager and the preview show it.
    func uiStickerPack(_ p: StickerPackSummary) -> StickerPack {
        StickerPack(id: p.id, key: p.key, title: p.title, author: p.author, isBlessed: p.isBlessed,
                    status: StickerPack.Status(rawValue: p.status.rawValue) ?? .known, cover: stickerImage(packId: p.id, stickerId: p.coverStickerId),
                    stickerCount: p.stickerCount,
                    stickers: p.stickers.map { Sticker(id: $0.id, emoji: $0.emoji, image: stickerImage(packId: p.id, stickerId: $0.id)) })
    }

    /// The previewed pack, once something of it is known here.
    var previewedStickerPack: StickerPack? {
        guard let id = stickerPackPreview?.id, let s = stickerState else { return nil }
        return s.packsById[id].map(uiStickerPack)
    }

    /// `markStickerAsFavorite` (storage sync follows in StickerService).
    func setStickerFavorite(packId: String, stickerId: Int, _ favorite: Bool) {
        guard let session = signalSession else { return }
        Task {
            do { try await session.stickers.setFavorite(packId: packId, stickerId: stickerId, favorite) } catch { Self.trace("sticker favourite failed: \(error)") }
        }
    }

    /// `showStickerPackPreview`: the service chooses the download using the stored pack status.
    func showStickerPackPreview(packId: String, packKey: String) {
        stickerPackPreview = (packId, packKey)
        guard let session = signalSession else { return }
        Task {
            do { try await session.stickers.loadPackForPreview(packId: packId, packKey: packKey) } catch {
                Self.trace("sticker pack preview failed: \(error)")
            }
        }
    }

    func downloadStickerPack(_ packId: String, key: String, status: StickerPack.Status?) {
        guard let session = signalSession else { return }
        let final = status.flatMap { StickerPackStatus(rawValue: $0.rawValue) } ?? .downloaded
        Task {
            do { try await session.stickers.download(packId: packId, packKey: key, finalStatus: final, actionSource: .ui) } catch { toast = .stickerPackInstallFailed }
        }
    }

    func installStickerPack(_ packId: String, key: String) {
        guard let session = signalSession else { return }
        Task {
            do { try await session.stickers.install(packId: packId, packKey: key, actionSource: .ui) } catch { toast = .stickerPackInstallFailed }
        }
    }

    /// `markStickerPackAsHidden(packId, true)`: "Sticker pack hidden", with Undo.
    func hideStickerPack(_ packId: String) {
        guard let session = signalSession else { return }
        Task {
            do { if try await session.stickers.hide(packId: packId) { toast = .stickerPackHidden(packId: packId) } } catch {
                Self.trace("sticker pack hide failed: \(error)")
            }
        }
    }

    /// `markStickerPackAsHidden(packId, false)` (the toast's Undo, the hidden packs' Unhide).
    func unhideStickerPack(_ packId: String) {
        guard let session = signalSession else { return }
        Task {
            do { try await session.stickers.unhide(packId: packId) } catch { Self.trace("sticker pack unhide failed: \(error)") }
        }
    }

    func uninstallStickerPack(_ packId: String) {
        guard let session = signalSession else { return }
        Task {
            do { try await session.stickers.uninstall(packId: packId, actionSource: .ui) } catch { Self.trace("sticker pack uninstall failed: \(error)") }
        }
    }

    /// A sticker's pixels (the plaintext from the sticker store → the media service), loaded once.
    func stickerImage(packId: String, stickerId: Int) -> RGBAImage? {
        let key = "\(packId)/\(stickerId)"
        if let hit = stickerImages[key] { return hit }
        guard let session = signalSession, !stickerLoading.contains(key) else { return nil }
        stickerLoading.insert(key)
        let media = media
        Task {
            defer { stickerLoading.remove(key) }
            guard let bytes = try? await session.stickers.stickerData(packId: packId, stickerId: stickerId),
                  let shown = try? await media.displayImage(bytes, maxDimension: 256) else { return }
            stickerImages[key] = RGBAImage(width: shown.width, height: shown.height, pixels: shown.rgba, scale: 2)
        }
        return nil
    }

    /// A sticker in the timeline from the installed pack's copy, with every frame when it
    /// animates (the picker and the manager show `stickerImage`'s first frame).
    func animatedStickerImage(packId: String, stickerId: Int) -> RGBAImage? {
        let key = "sticker:\(packId)/\(stickerId)"
        if let hit = images[key] { return hit }
        guard let session = signalSession, !stickerLoading.contains(key) else { return nil }
        stickerLoading.insert(key)
        let media = media
        Task {
            defer { stickerLoading.remove(key) }
            guard let bytes = try? await session.stickers.stickerData(packId: packId, stickerId: stickerId),
                  let shown = await Self.decodeForDisplay(bytes, media: media, maxDimension: 256, animated: true) else { return }
            storeImage(shown, key: key)
        }
        return nil
    }

    /// `sendStickerMessage` to the open conversation.
    func sendSticker(packId: String, stickerId: Int) {
        guard let session = signalSession, let c = selectedConversation else { return }
        Task {
            do {
                if c.kind == .group {
                    guard let key = c.masterKey else { return }
                    _ = try await session.messenger.sendSticker(packId: packId, stickerId: stickerId, masterKey: key)
                } else if let to = c.serviceId {
                    _ = try await session.messenger.sendSticker(packId: packId, stickerId: stickerId, to: to)
                }
            } catch {
                Self.trace("sticker send failed: \(error)")
            }
        }
    }

    /// `addRecentGif`
    func addRecentGif(_ gif: FunGifItem) {
        guard let db = clientDatabase else { return }
        let recent = RecentGif(id: gif.id, title: gif.title, description: gif.description,
                               previewMedia: .init(url: gif.previewMedia.url.absoluteString, width: gif.previewMedia.width, height: gif.previewMedia.height),
                               attachmentMedia: .init(url: gif.attachmentMedia.url.absoluteString, width: gif.attachmentMedia.width,
                                                      height: gif.attachmentMedia.height))
        Task { try? await db.pool.write { try RecentGifs.add($0, recent) } }
    }

    /// `removeRecentGif`
    func removeRecentGif(_ id: String) {
        guard let db = clientDatabase else { return }
        Task { try? await db.pool.write { try RecentGifs.remove($0, id: id) } }
    }

    /// The recent GIFs as the picker's items.
    var recentGifItems: [FunGifItem] {
        recentGifs.compactMap { g in
            guard let preview = URL(string: g.previewMedia.url), let full = URL(string: g.attachmentMedia.url) else { return nil }
            return FunGifItem(id: g.id, title: g.title, description: g.description,
                              previewMedia: FunGifMedia(url: preview, width: g.previewMedia.width, height: g.previewMedia.height),
                              attachmentMedia: FunGifMedia(url: full, width: g.attachmentMedia.width, height: g.attachmentMedia.height))
        }
    }

    /// The GIF panel's data (no in-picker preview playback).
    var gifSource: FunGifsDataSource {
        let giphy = giphy
        func page(_ r: PaginatedGifResults) -> FunGifsPage {
            FunGifsPage(next: r.next, gifs: r.gifs.map { g in
                FunGifItem(id: g.id, title: g.title, description: g.description,
                           previewMedia: FunGifMedia(url: g.previewMedia.url, width: g.previewMedia.width, height: g.previewMedia.height),
                           attachmentMedia: FunGifMedia(url: g.attachmentMedia.url, width: g.attachmentMedia.width, height: g.attachmentMedia.height))
            })
        }
        return FunGifsDataSource(trending: { limit, offset in
            guard let giphy else { throw MediaProcessingError.undecodable("not ready") }
            return page(try await giphy.trending(limit: limit, offset: offset))
        }, search: { q, limit, offset in
            guard let giphy else { throw MediaProcessingError.undecodable("not ready") }
            return page(try await giphy.search(q, limit: limit, offset: offset))
        }, previewPlayer: { [weak self] item in
            // The fixed-width preview MP4, decoded in the media service, looping.
            guard let self, let giphy, let data = try? await giphy.file(item.previewMedia.url),
                  let opened = try? await self.media.openVideo(data) else { return nil }
            let engine = VideoPlaybackEngine()
            engine.isLooping = true
            await engine.load(XPCVideoSource(media: self.media, session: opened.session), duration: opened.info.duration, rotation: opened.info.rotation)
            return engine
        })
    }

    // MARK: GIFs in the timeline

    /// A GIF attachment's looping player, opened in the media service once its file is here
    /// (at most 8 open; the oldest is closed).
    func gifPlayer(for a: SignalCore.MessageAttachment) -> VideoPlaybackEngine? {
        guard let path = a.path, a.isDownloaded else { return nil }
        if let p = gifPlayers[path] { return p }
        guard let session = signalSession, !gifLoading.contains(path) else { return nil }
        gifLoading.insert(path)
        let store = session.attachmentStore, media = media
        Task {
            defer { gifLoading.remove(path) }
            guard let bytes = try? await Task.detached(operation: { try store.plaintext(of: a) }).value ?? nil,
                  let opened = try? await media.openVideo(bytes) else { return Self.trace("gif: could not open") }
            let engine = VideoPlaybackEngine()
            engine.isLooping = true
            await engine.load(XPCVideoSource(media: media, session: opened.session), duration: opened.info.duration, rotation: opened.info.rotation)
            gifPlayers[path] = engine
            gifOrder.append(path)
            while gifOrder.count > 8 {
                let old = gifOrder.removeFirst()
                if let p = gifPlayers.removeValue(forKey: old) { await p.unload() }
            }
        }
        return nil
    }

    func closeGifPlayers() {
        let players = gifPlayers.values
        gifPlayers.removeAll()
        gifOrder = []
        Task { for p in players { await p.unload() } }
    }

    // MARK: editing (setMessageToEdit)

    /// `canEditMessage`: our own text message, not deleted or a poll, sent within a day (any
    /// time in Note to Self).
    func canEdit(_ m: TimelineMessage, noteToSelf: Bool) -> Bool {
        MessageEditPolicy.allowed(outgoing: m.direction == .outgoing, deleted: m.isDeleted, sms: false,
                                  poll: m.poll != nil, hasBody: !m.body.isEmpty, noteToSelf: noteToSelf,
                                  sentAt: m.sentAt, now: Int64(Date().timeIntervalSince1970 * 1000))
    }

    /// `MESSAGE_MAX_EDIT_COUNT`: versions of a message (outside Note to Self) past which it
    /// cannot be edited again.
    static let maxEditCount = 10

    /// Starts editing a message: its text goes into the composer. A message edited too often
    /// (`isWithinMaxEdits`) shows MessageMaxEditsModal instead.
    func startEdit(_ messageId: String, noteToSelf: Bool) {
        guard let m = messages.first(where: { $0.id == messageId }) else { return }
        guard MessageEditPolicy.withinLimit(m.editHistory.count, noteToSelf: noteToSelf) else {
            composeError = ComposeError(key: "icu:MessageMaxEditsModal__Description", args: [:], titleKey: "icu:MessageMaxEditsModal__Title",
                                        numbers: ["max": Double(Self.maxEditCount)])
            return
        }
        selectedMessageIds = nil
        quotedMessageId = nil
        editingMessageId = messageId
        draft = m.body
    }

    /// ↑ in an empty composer: the newest message we can edit (`lastEditableMessageId`).
    func editLastMessage(noteToSelf: Bool) -> Bool {
        guard let m = messages.last(where: { $0.direction == .outgoing }), canEdit(m, noteToSelf: noteToSelf) else { return false }
        startEdit(m.id, noteToSelf: noteToSelf)
        return true
    }

    func discardEdit() {
        editingMessageId = nil
        draft = ""
    }

    /// ⌘⇧E (`Keyboard--toggle-reaction-picker`): the reaction picker of the newest message in
    /// the open chat that can be reacted to (not deleted; ours once sent).
    func toggleReactionPickerShortcut() {
        guard let target = messages.last(where: { m in
            m.notice == nil && !m.isDeleted && (m.direction == .incoming || m.status.map { $0 != .pending && $0 != .failed } ?? true)
        }) else { return }
        reactionPickerMessageId = target.id
        reactionPickerCount += 1
    }

    /// `retryMessageSend`
    func retrySend(_ messageId: String) {
        guard let session = signalSession else { return }
        Task {
            do { try await session.messenger.retrySend(messageId: messageId) } catch { Self.trace("retry failed: \(error)") }
        }
    }

    // MARK: polls

    /// A stored poll as the bubble's: each option's voters (whether each is us), totals.
    func messagePoll(_ p: TimelinePoll) -> MessagePoll {
        let me = conversations.first { $0.kind == .private && $0.serviceId != nil && $0.serviceId == ourAci }?.id
        var out = MessagePoll(question: p.question, options: p.options)
        out.allowMultiple = p.allowMultiple
        out.terminated = p.terminated
        let voters = p.votes.filter { !$0.optionIndexes.isEmpty }
        for v in voters {
            for i in v.optionIndexes where p.options.indices.contains(i) { out.votesByOption[i, default: []].append(v.fromConversationId == me) }
        }
        out.totalNumVotes = out.votesByOption.values.reduce(0) { $0 + $1.count }
        out.uniqueVoters = voters.count
        return out
    }

    /// `sendPollVote`: our choice (an empty list retracts).
    func vote(_ messageId: String, _ optionIndexes: [Int]) {
        guard let session = signalSession else { return }
        Task {
            do { try await session.messenger.vote(on: messageId, optionIndexes: optionIndexes) } catch { Self.trace("vote failed: \(error)") }
        }
    }

    /// `endPoll`: our poll stops taking votes (a poll-terminate message to the chat).
    func endPoll(_ messageId: String) {
        guard let session = signalSession else { return }
        Task {
            do { try await session.messenger.endPoll(messageId) } catch { Self.trace("end poll failed: \(error)") }
        }
    }

    /// PollCreateModal's poll, to the open chat.
    func createPoll(_ p: PollCreateType) {
        isCreatingPoll = false
        guard let session = signalSession, let id = selectedConversationId else { return }
        Task {
            do {
                _ = try await session.messenger.createPoll(question: p.question, options: p.options, allowMultiple: p.allowMultiple, conversationId: id)
            } catch {
                Self.trace("poll failed: \(error)")
            }
        }
    }
}

/// What the sticker observation reports (one value, so it is compared as one).
struct StickerObservation: Equatable, Sendable {
    var state: StickerManagerState
    var favorites: Bool
    var privateReply: Bool
    /// `desktop.stickerPackHiding` (isHidingStickerPacksEnabled).
    var hidePacks: Bool
    var shareContact: Bool
    /// Ending a group for everyone (`desktop.groupTerminate.send`).
    var terminateGroup: Bool
    /// Deleting a removed member's, or an ended group's, messages (`desktop.groupSuperRemove.send`).
    var groupSuperRemove: Bool
    /// Muting someone else in a call (`desktop.remoteMute.send`).
    var remoteMute: Bool
    /// `global.groupsv2.maxGroupSize` / `global.groupsv2.groupSizeHardLimit`
    var groupSizeRecommended: Int?
    var groupSizeHard: Int?
}

extension TimelineQuote {
    init(composing message: TimelineMessage, author: String) {
        self.init(sentAt: message.sentAt, authorAci: author, text: message.body.isEmpty ? nil : message.body,
                  isGiftBadge: false, messageId: message.id)
        isViewOnce = message.isViewOnce
        if isViewOnce {
            text = nil
            attachmentContentType = "image/jpeg"
        } else if let first = message.attachments.first {
            attachmentContentType = first.attachment.contentType
            attachmentFileName = first.attachment.fileName
        }
    }
}
