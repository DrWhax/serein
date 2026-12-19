// The Stories tab over SignalCore's story feed (upstream SmartStories / SmartStoryViewer /
// SmartStoryCreator / SmartSendStoryModal): stories grouped by sender or group, My Stories by
// list, a viewer that advances every five seconds and marks stories viewed, the text-story
// creator and media stories, and the send modal to pick lists and groups.

import Foundation
import SignalCore
import SignalI18n
import SignalText
import SignalUI
import SwiftUI

struct StoriesScreen: View {
    @Bindable var model: AppModel
    @Bindable var session: SignalSession
    let i18n: Localizer

    /// The stories open in the viewer and the current one.
    @State private var viewing: [StoryFeedItem] = []
    @State private var index = 0
    @State private var progress = 0.0
    @State private var paused = false
    @State private var creatingText = false
    /// A finished draft waiting for its audience (the send modal).
    @State private var draft: StoryDraft?
    /// Over the viewer: a story's details, or its views / replies; confirmations.
    @State private var detailsStoryId: String?
    @State private var viewsNReplies: ViewsNReplies?
    @State private var confirmDeleteStoryId: String?
    @State private var confirmHide: (conversationId: String, name: String)?
    /// MyStories "Forward", and the story settings.
    @State private var forwardStoryId: String?
    @State private var showingSettings = false
    /// Where closing the viewer goes, when it was opened from a chat or contact.
    @State private var returnTo: NavTab?
    /// The video story on screen, playing (its sound per `hasAllStoriesUnmuted`).
    @State private var storyVideo: StoryVideo?

    struct StoryVideo {
        var storyId: String
        var player: VideoPlaybackEngine
        var hasAudio: Bool
        var duration: Double
    }
    /// The send dialog's groups (members, announcements only, admin), read when it opens.
    @State private var storyGroups: [String: StoryGroupState] = [:]
    /// What the send dialog picked so far: each list's or group's members (`onSelectedStoryList`),
    /// whose safety numbers are checked before the story goes out.
    @State private var storySelection: [String: [String]] = [:]

    struct ViewsNReplies: Equatable {
        var storyId: String
        var target: StoryViewTarget
    }

    enum StoryDraft {
        case text(TextAttachmentData)
        case media(SignalSession.StagedAttachment)
    }

    /// getStoryDuration (ms → s): text 5 s, +1 s per 15 characters past the first 15, +2 s with
    /// a link; a video its length (at most 30 s), a GIF three loops (5–30 s); a caption as
    /// text; nil while the media is not here (the story waits).
    static func storyDuration(_ item: StoryFeedItem, videoDuration: Double?) -> Double? {
        let media = item.media.map { a in
            StoryMediaTiming(failed: a.pending == false && !a.isDownloaded && a.cdnKey == nil, isDownloaded: a.isDownloaded,
                             isGIF: (a.flags ?? 0) & 8 != 0, isVideo: AttachmentPolicy.isVideo(a.contentType), caption: a.caption)
        }
        return storyDuration(text: item.text.map { $0.text ?? "" }, hasLinkPreview: item.text?.preview != nil, media: media,
                             videoDuration: videoDuration)
    }

    struct StoryMediaTiming {
        var failed: Bool
        var isDownloaded: Bool
        var isGIF: Bool
        var isVideo: Bool
        var caption: String?
    }

    static func storyDuration(text: String?, hasLinkPreview: Bool, media: StoryMediaTiming?, videoDuration: Double?) -> Double? {
        let base = 5.0, maxVideo = 30.0
        func extra(_ s: String) -> Double { (ceil(Double(s.count) / 15) - 1) }
        if let text { return base + extra(text) + (hasLinkPreview ? 2 : 0) }
        guard let a = media, !a.failed else { return base }
        guard a.isDownloaded else { return nil }
        if a.isGIF || a.isVideo {
            guard let d = videoDuration else { return nil }
            return a.isGIF ? min(max(d * 3, base), maxVideo) : min(d, maxVideo)
        }
        if let caption = a.caption, !caption.isEmpty { return base + extra(caption) }
        return base
    }

    var body: some View {
        StoriesTab(me: me, myStories: myStories, stories: incoming(hidden: false), hiddenStories: incoming(hidden: true),
                   hasViewReceiptSetting: session.accountSettings.storyViewReceipts,
                   preferredLeftPaneWidth: model.preferredLeftPaneWidth, navTabsCollapsed: model.navTabsCollapsed, isCreatingStory: creatingText,
                   actions: actions) {
            TextStoryCreator(linkPreview: session.storyCreatorLinkPreview, debouncedMaybeGrabLinkPreview: { session.grabStoryLinkPreview($0) },
                             onClose: { creatingText = false; session.resetStoryLinkPreview() }, onDone: { t in
                creatingText = false
                draft = .text(t)
            })
        }
        .overlay { viewer }
        .onAppear(perform: openRequestedStories)
        .onChange(of: session.userStoriesRequest) { openRequestedStories() }
        .overlay { sendModal }
        .overlay { forwardModal }
        .overlay { settingsModal }
    }

    // MARK: data

    func conversation(for serviceId: String) -> StoryConversation {
        if serviceId == session.ourAci {
            let mine = session.contacts[serviceId]
            return StoryConversation(id: serviceId, title: i18n("icu:you"), color: mine?.color ?? "A200", avatar: session.avatarImage(mine?.avatar))
        }
        let c = session.contacts[serviceId]
        let title = c?.title ?? i18n("icu:unknownContact")
        return StoryConversation(id: serviceId, title: title, firstName: c?.titleShort,
                                 color: c?.color ?? "A200", avatar: session.avatarImage(c?.avatar))
    }

    func group(_ id: String?) -> StoryConversation? {
        guard let id, let c = session.conversation(id) else { return nil }
        return StoryConversation(id: id, title: c.title, color: c.color, avatar: session.avatarImage(c.avatar))
    }

    var me: StoryConversation { conversation(for: session.ourAci ?? "") }

    func attachment(_ item: StoryFeedItem) -> StoryAttachmentData? {
        if let t = item.text {
            var data = TextAttachmentData(text: t.text, textStyle: TextAttachmentStyle(rawValue: t.textStyle), textForegroundColor: t.textForegroundColor,
                                          textBackgroundColor: t.textBackgroundColor, color: t.color)
            if !t.gradientColors.isEmpty {
                data.gradient = StoryGradient(angle: Double(t.gradientAngle ?? 0), startColor: t.gradientColors.first, endColor: t.gradientColors.last,
                                              colors: t.gradientColors, positions: t.gradientPositions.isEmpty ? nil : t.gradientPositions.map(Double.init))
            }
            if let p = t.preview {
                let size = p.image.flatMap { a in a.width.flatMap { w in a.height.map { CGSize(width: w, height: $0) } } }
                data.preview = StoryLinkPreviewData(url: p.url, title: p.title, description: p.description, image: p.image.flatMap { session.image(for: $0) },
                                                    imageSize: size, domain: LinkPreviewRules.domain(p.url))
            }
            return StoryAttachmentData(contentType: "text/x-signal-story", textAttachment: data, width: nil, height: nil)
        }
        guard let a = item.media else { return nil }
        let image = session.image(for: a)
        return StoryAttachmentData(contentType: a.contentType, image: image, thumbnail: image, width: a.width, height: a.height,
                                   isNotResolved: !a.isDownloaded, pending: a.pending ?? false)
    }

    func view(_ item: StoryFeedItem) -> StoryViewData {
        let status: StorySendStatus = item.sendStatuses.contains("Failed")
            ? (item.sendStatuses.allSatisfy { $0 == "Failed" } ? .failed : .partiallySent)
            : item.sendStatuses.contains("Pending") ? .sending : .sent
        return StoryViewData(messageId: item.id, sender: conversation(for: item.author), attachment: attachment(item), isUnread: item.isUnread,
                             timestamp: Date(milliseconds: item.sentAt), sendStatus: status, views: item.isOutgoing ? item.views : nil,
                             hasLocalFile: item.media?.isDownloaded ?? false)    // text stories have no file to save
    }

    /// Incoming stories: one row per sender (or group), its newest story; unread first upstream.
    var incomingGroups: [(key: String, items: [StoryFeedItem])] {
        var order: [String] = []
        var byKey: [String: [StoryFeedItem]] = [:]
        for item in session.stories where !item.isOutgoing {
            let key = item.groupConversationId ?? item.author
            if byKey[key] == nil { order.append(key) }
            byKey[key, default: []].append(item)
        }
        return order.map { ($0, byKey[$0] ?? []) }
    }

    /// The visible (or, `hidden`, the "Hidden stories") rows.
    func incoming(hidden: Bool) -> [ConversationStoryData] {
        incomingGroups.compactMap { key, items in
            guard let newest = items.first, newest.isHidden == hidden else { return nil }
            var v = view(newest)
            v.isUnread = items.contains { $0.isUnread }
            return ConversationStoryData(conversationId: key, group: group(newest.groupConversationId), storyView: v)
        }
    }

    var myStories: [MyStoryList] {
        var order: [String] = []
        var byKey: [String: [StoryFeedItem]] = [:]
        for item in session.stories where item.isOutgoing {
            let key = item.groupConversationId ?? item.distributionListId ?? StoryStore.myStoryId
            if byKey[key] == nil { order.append(key) }
            byKey[key, default: []].append(item)
        }
        return order.map { key in
            let name = key == StoryStore.myStoryId ? i18n("icu:Stories__mine")
                : group(key)?.title ?? session.storyLists.first { $0.id == key }?.name ?? ""
            return MyStoryList(id: key, name: name, stories: (byKey[key] ?? []).map(view))
        }
    }

    var actions: StoriesActions {
        var a = StoriesActions()
        a.onAddText = {
            session.resetStoryLinkPreview()
            creatingText = true
        }
        a.onAddMedia = {
            Task { if let staged = await session.pickStoryMedia() { draft = .media(staged) } }
        }
        a.viewUserStories = { key, _ in
            guard let g = incomingGroups.first(where: { $0.key == key }) else { return }
            // Oldest unread first, as upstream; else from the oldest.
            let items = Array(g.items.reversed())
            open(items, at: items.firstIndex { $0.isUnread } ?? 0)
        }
        a.viewStory = { id in
            let mine = session.stories.filter(\.isOutgoing)
            if let i = mine.firstIndex(where: { $0.id == id }) { open(Array(mine), at: i) }
        }
        a.showConversation = { id in
            model.selectedTab = .chats
            // A sender's row is keyed by their service id: open their chat.
            let items = incomingGroups.first { $0.key == id }?.items
            session.open(conversationId: items?.first.map { $0.groupConversationId ?? $0.conversationId } ?? id)
        }
        a.toggleHideStories = { key in
            guard let item = incomingGroups.first(where: { $0.key == key })?.items.first else { return }
            session.toggleHideStories(item.groupConversationId ?? item.conversationId)
        }
        a.showStoriesSettings = { showingSettings = true }
        a.saveStory = { session.saveStory($0.messageId) }
        a.deleteStoryForEveryone = { session.deleteStoryForEveryone($0.messageId) }
        a.forwardStory = { forwardStoryId = $0.messageId }
        a.retryMessageSend = { session.retryStory($0) }
        a.onToggleNavTabsCollapse = { model.navTabsCollapsed = $0 }
        a.savePreferredLeftPaneWidth = { model.preferredLeftPaneWidth = $0 }
        return a
    }

    // MARK: viewer

    func open(_ items: [StoryFeedItem], at i: Int) {
        guard !items.isEmpty else { return }
        viewing = items
        index = min(max(i, 0), items.count - 1)
        progress = 0
        paused = false
        session.markStoryViewed(items[index].id)
    }

    func close() {
        stopStoryVideo()
        viewing = []
        detailsStoryId = nil
        viewsNReplies = nil
        if let returnTo {
            self.returnTo = nil
            model.selectedTab = returnTo
        }
    }

    /// A chat's or contact's stories, asked for from outside the tab.
    func openRequestedStories() {
        guard let request = session.userStoriesRequest else { return }
        session.userStoriesRequest = nil
        guard incomingGroups.contains(where: { $0.key == request.key }) else { return }
        actions.viewUserStories(request.key, false)
        if !viewing.isEmpty { returnTo = request.returnTo }
    }

    /// What the duration depends on, so the timer restarts once it is known.
    func durationKey(_ item: StoryFeedItem) -> String {
        "\(item.media?.isDownloaded ?? true)-\(storyVideo?.storyId == item.id ? storyVideo?.duration ?? 0 : 0)"
    }

    /// A downloaded video (or GIF) story plays, muted unless stories were unmuted; the one
    /// before stops.
    func loadStoryVideo(_ item: StoryFeedItem) async {
        if storyVideo?.storyId != item.id { stopStoryVideo() }
        guard let a = item.media, a.isDownloaded, AttachmentPolicy.isVideo(a.contentType), storyVideo == nil else { return }
        guard let (player, info) = try? await session.makeVideoPlayer(a) else { return }
        guard !Task.isCancelled, viewing.indices.contains(index), viewing[index].id == item.id else { return await player.unload() }
        player.audio?.isMuted = !session.hasAllStoriesUnmuted
        storyVideo = StoryVideo(storyId: item.id, player: player, hasAudio: info.hasAudio, duration: info.duration)
        if !paused { await player.play() }
    }

    func stopStoryVideo() {
        guard let v = storyVideo else { return }
        storyVideo = nil
        Task { await v.player.unload() }
    }

    func step(_ delta: Int) {
        let next = index + delta
        guard viewing.indices.contains(next) else { return close() }
        index = next
        progress = 0
        session.markStoryViewed(viewing[index].id)
    }

    @ViewBuilder var viewer: some View {
        if viewing.indices.contains(index) {
            let item = viewing[index]
            let current = session.stories.first { $0.id == item.id } ?? item
            StoryViewer(data: StoryViewerData(story: view(current), group: group(current.groupConversationId),
                                              distributionListName: session.storyLists.first { $0.id == current.distributionListId }?.name,
                                              isMe: current.isOutgoing, numStories: viewing.count, currentIndex: index, progress: progress,
                                              canReply: current.canReply && !current.isOutgoing, isGroupStory: current.groupConversationId != nil,
                                              isSent: current.isOutgoing, hasViewReceiptSetting: session.accountSettings.storyViewReceipts,
                                              viewCount: current.views, isHidden: current.isHidden,
                                              playing: storyVideo?.storyId == current.id ? storyVideo : nil,
                                              unmuted: session.hasAllStoriesUnmuted),
                        actions: {
                var a = StoryViewerActions()
                a.onClose = { close() }
                // The speaker button on a story without sound.
                a.showNoSoundToast = { session.toast = .storyMuted }
                a.setHasAllStoriesUnmuted = { on in
                    session.hasAllStoriesUnmuted = on
                    storyVideo?.player.audio?.isMuted = !on
                }
                a.viewNext = { step(1) }
                a.viewPrevious = { step(-1) }
                a.setPaused = { paused = $0 }
                a.goToConversation = {
                    close()
                    model.selectedTab = .chats
                    session.open(conversationId: current.groupConversationId ?? current.conversationId)
                }
                a.showDetails = {
                    paused = true
                    detailsStoryId = current.id
                }
                a.showReplies = {
                    paused = true
                    viewsNReplies = ViewsNReplies(storyId: current.id, target: current.isOutgoing && current.groupConversationId == nil ? .views : .replies)
                }
                a.deleteStory = {
                    paused = true
                    confirmDeleteStoryId = current.id
                }
                a.hideStory = {
                    let id = current.groupConversationId ?? current.conversationId
                    if current.isHidden {
                        session.toggleHideStories(id)
                    } else {
                        paused = true
                        confirmHide = (id, group(current.groupConversationId)?.title ?? conversation(for: current.author).title)
                    }
                }
                a.retrySend = { session.retryStory(current.id) }
                return a
            }())
            // Also with the focus still in a chat's composer, as when opened from a conversation;
            // the viewer's own dialogs take Escape first.
            .windowKeys { key in
                guard key == .escape, viewsNReplies == nil, detailsStoryId == nil, confirmDeleteStoryId == nil, confirmHide == nil,
                      forwardStoryId == nil, !showingSettings, !creatingText, draft == nil else { return false }
                close()
                return true
            }
            .overlay { storyModals(current) }
            .task(id: "\(current.id)-\(current.media?.isDownloaded ?? false)") { await loadStoryVideo(current) }
            .onChange(of: paused) { _, now in
                guard let player = storyVideo?.player else { return }
                if now { player.pause() } else { Task { await player.play() } }
            }
            .task(id: "\(item.id)-\(paused)-\(durationKey(current))") {
                // The story's duration (getStoryDuration), then the next one.
                guard !paused, let duration = Self.storyDuration(current, videoDuration: storyVideo?.storyId == current.id ? storyVideo?.duration : nil)
                else { return }
                let start = ContinuousClock.now - .milliseconds(Int(progress * duration * 1000))
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(50))
                    let elapsed = Double((ContinuousClock.now - start).components.attoseconds) / 1e18 + Double((ContinuousClock.now - start).components.seconds)
                    progress = min(1, elapsed / duration)
                    if progress >= 1 { step(1); return }
                }
            }
        }
    }

    // MARK: send

    @ViewBuilder var sendModal: some View {
        if let draft {
            let attachment: StoryAttachmentData = switch draft {
            case .text(let t): StoryAttachmentData(contentType: "text/x-signal-story", textAttachment: t, width: nil, height: nil)
            case .media(let m): StoryAttachmentData(contentType: m.contentType, image: m.preview, thumbnail: m.preview, width: m.width, height: m.height)
            }
            SendStoryModal(draftAttachment: attachment, candidateConversations: candidates, distributionLists: lists, groupConversations: groups,
                           groupStories: [], ourConversationId: session.ourAci, me: ConversationAvatarData(title: me.title, color: me.color),
                           signalConnections: candidates, actions: {
                var a = SendStoryActions()
                a.onClose = { self.draft = nil }
                a.onSend = { listIds, conversationIds in
                    let content: OutgoingStoryContent = switch draft {
                    case .text(let t): textStory(t)
                    case .media(let m): .file(OutgoingAttachment(data: m.data, contentType: m.contentType, fileName: m.fileName))
                    }
                    // `blockSendUntilConversationsAreVerified` for the story's recipients.
                    let members = (listIds + conversationIds).flatMap { storySelection[$0] ?? [] }
                    session.sendStoryAfterReview(content, listIds: listIds, groupConversationIds: conversationIds, recipients: members)
                    self.draft = nil
                }
                a.onSelectedStoryList = { conversationId, listId, serviceIds in storySelection[listId ?? conversationId] = serviceIds }
                a.onDeleteList = { session.deleteStoryList($0) }
                a.onDistributionListCreated = { name, viewers in
                    let id = UUID().uuidString.lowercased()
                    session.createStoryList(id: id, name: name, members: viewers)
                    return id
                }
                a.toggleGroupsForStorySend = { ids in session.setGroupStorySendMode(ids, always: true) }
                a.settings = settingsActions
                return a
            }())
            .onAppear {
                session.loadComposable()
                storySelection = [:]
            }
            .task { await loadStoryGroups() }
        }
    }

    /// A text story with its link preview (and the preview's image to upload).
    func textStory(_ t: TextAttachmentData) -> OutgoingStoryContent {
        var s = Self.storyText(t)
        guard let p = t.preview else { return .text(s) }
        let sent = session.storyLinkPreviewForSend(p)
        s.preview = sent.preview
        session.resetStoryLinkPreview()
        return .text(s, previewImage: sent.image)
    }

    static func storyText(_ t: TextAttachmentData) -> StoryText {
        StoryText(text: t.text, textStyle: t.textStyle?.rawValue ?? 0, textForegroundColor: t.textForegroundColor, textBackgroundColor: t.textBackgroundColor,
                  color: t.color, gradientAngle: t.gradient.map { Int($0.angle) },
                  gradientColors: t.gradient.map { $0.colors ?? [$0.startColor, $0.endColor].compactMap { $0 } } ?? [],
                  gradientPositions: t.gradient?.positions?.map(Float.init) ?? [])
    }

    var candidates: [SearchableConversation] {
        session.composable.filter { $0.kind == .private }.map {
            SearchableConversation(listItem: ContactListItemData(id: $0.serviceId ?? $0.id, title: $0.title,
                                                                 avatar: ConversationAvatarData(title: $0.title, color: $0.color)))
        }
    }

    var lists: [StoryDistributionList] {
        let byId = Dictionary(candidates.map { ($0.listItem.id, $0) }, uniquingKeysWith: { a, _ in a })
        return session.storyLists.map { l in
            StoryDistributionList(id: l.id, name: l.id == StoryStore.myStoryId ? i18n("icu:Stories__mine") : l.name, allowsReplies: l.allowsReplies,
                                  isBlockList: l.isBlockList, members: l.members.compactMap { byId[$0] })
        }
    }

    /// A group as the send dialog needs it: who gets the story, and whether we may post.
    struct StoryGroupState {
        var members: [String]
        var announcementsOnly: Bool
        var areWeAdmin: Bool
        var terminated: Bool
    }

    var groups: [GroupStoryInfo] {
        session.composable.filter { $0.kind == .group }.map { c in
            let state = storyGroups[c.id]
            var g = GroupStoryInfo(id: c.id, title: c.title, avatar: ConversationAvatarData(title: c.title, conversationType: .group, color: c.color),
                                   membersCount: c.membersCount, memberServiceIds: state?.members)
            g.announcementsOnly = state?.announcementsOnly ?? false
            g.areWeAdmin = state?.areWeAdmin ?? false
            g.terminated = state?.terminated ?? false
            return g
        }.filter { !$0.terminated }
    }

    func loadStoryGroups() async {
        guard let db = session.clientDatabase else { return }
        let ids = session.composable.filter { $0.kind == .group }.map(\.id)
        let me = session.ourAci ?? ""
        let states = (try? await db.pool.read { db in
            try ids.compactMap { id in try ConversationQueries.details(db, conversationId: id)?.group.map { (id, $0) } }
        }) ?? []
        storyGroups = Dictionary(states.map { id, g in
            (id, StoryGroupState(members: g.membersV2.map(\.aci).filter { $0 != me }, announcementsOnly: g.announcementsOnly, areWeAdmin: g.isAdmin(me),
                                 terminated: g.terminated))
        }, uniquingKeysWith: { a, _ in a })
    }
}

// MARK: - story modals

extension StoriesScreen {
    /// Over the viewer: details, views / replies, and the delete and hide confirmations.
    @ViewBuilder func storyModals(_ current: StoryFeedItem) -> some View {
        if detailsStoryId == current.id {
            StoryDetailsLoader(screen: self, item: current) {
                detailsStoryId = nil
                paused = false
            }
        }
        if let v = viewsNReplies, v.storyId == current.id {
            StoryViewsNRepliesLoader(screen: self, item: current, target: v.target) {
                viewsNReplies = nil
                paused = false
            }
        }
        if confirmDeleteStoryId == current.id {
            AxoBaseDialog.Host {
                AxoConfirmDialog.Root(title: nil, description: i18n("icu:MyStories__delete")) {
                    AxoConfirmDialog.Cancel(i18n("icu:cancel")) {
                        confirmDeleteStoryId = nil
                        paused = false
                    }
                    AxoConfirmDialog.Action(i18n("icu:delete"), variant: .strongDestructive) {
                        confirmDeleteStoryId = nil
                        session.deleteStoryForEveryone(current.id)
                        step(1)
                    }
                }
            }
        }
        if let hide = confirmHide {
            AxoBaseDialog.Host {
                AxoConfirmDialog.Root(title: nil, description: i18n("icu:StoryListItem__hide-modal--body", ["name": .string(hide.name)])) {
                    AxoConfirmDialog.Cancel(i18n("icu:cancel")) {
                        confirmHide = nil
                        paused = false
                    }
                    AxoConfirmDialog.Action(i18n("icu:StoryListItem__hide-modal--confirm"), variant: .strongPrimary) {
                        confirmHide = nil
                        session.toggleHideStories(hide.conversationId)
                        close()
                    }
                }
            }
        }
    }

    func recipient(_ serviceId: String?, status: SendStatus, at: Int64?) -> StoryDetailsRecipient {
        let c = conversation(for: serviceId ?? "")
        return StoryDetailsRecipient(id: serviceId ?? UUID().uuidString, title: c.title, color: c.color, avatar: c.avatar, status: status,
                                     updatedAt: at.map { Date(milliseconds: $0) })
    }

    /// MyStories "Forward": the story's media (or text) to chats.
    @ViewBuilder var forwardModal: some View {
        if let id = forwardStoryId, let item = session.stories.first(where: { $0.id == id }) {
            let draft = MessageForwardDraft(messageBody: item.text?.text ?? "", isSticker: false, hasVoiceMessage: false,
                                            attachmentCount: item.media == nil ? 0 : 1, attachmentsDownloaded: item.media?.isDownloaded ?? true)
            ForwardMessagesModal(drafts: [draft], candidateConversations: ChatDialogs.forwardCandidates(session, i18n),
                                 doForwardMessages: { targets, edited in
                                     forwardStoryId = nil
                                     session.doForwardStory(id, to: targets, body: edited.first?.messageBody)
                                 },
                                 onClose: { forwardStoryId = nil }, showCannotForwardEmptyToast: { session.toast = .cannotForwardEmptyMessage })
        }
    }

    // MARK: settings

    @ViewBuilder var settingsModal: some View {
        if showingSettings {
            let byId = Dictionary(candidates.map { ($0.listItem.id, $0) }, uniquingKeysWith: { a, _ in a })
            let settingsLists = session.storyLists.map { l in
                StoryDistributionList(id: l.id, name: l.name, allowsReplies: l.allowsReplies, isBlockList: l.isBlockList,
                                      members: l.members.compactMap { byId[$0] })
            }
            StoriesSettingsModal(candidateConversations: candidates, distributionLists: settingsLists, groupStories: groupStories,
                                 signalConnectionsCount: candidates.count, me: ConversationAvatarData(title: me.title, color: me.color),
                                 storyViewReceiptsEnabled: session.accountSettings.storyViewReceipts, regionCode: nil, actions: settingsActions)
            .onAppear { session.loadComposable() }
        }
    }

    /// Story settings' actions (also the send dialog's, which edits lists and My Story too).
    var settingsActions: StoriesSettingsActions {
        var a = StoriesSettingsActions()
        a.hideStoriesSettings = { showingSettings = false }
        a.onDeleteList = { session.deleteStoryList($0) }
        a.toggleGroupsForStorySend = { ids in
            let current = Set(groupStories.map(\.id))
            session.setGroupStorySendMode(ids.filter { !current.contains($0) }, always: true)
            session.setGroupStorySendMode(ids.filter { current.contains($0) }, always: false)
        }
        a.onDistributionListCreated = { name, viewers in session.createStoryList(name: name, members: viewers) }
        a.onHideMyStoriesFrom = { session.updateStoryList(StoryStore.myStoryId, isBlockList: true, members: $0) }
        a.onRemoveMembers = { listId, ids in
            let members = session.storyLists.first { $0.id == listId }?.members ?? []
            session.updateStoryList(listId, members: members.filter { !ids.contains($0) })
        }
        a.onRepliesNReactionsChanged = { listId, allows in session.updateStoryList(listId, allowsReplies: allows) }
        a.onStoryViewReceiptsChange = { session.setStoryViewReceipts($0) }
        a.onViewersUpdated = { listId, ids in
            // My Story's "Only share with…" is an allow list; other lists just take the viewers.
            session.updateStoryList(listId, isBlockList: listId == StoryStore.myStoryId ? false : nil, members: ids)
        }
        a.setMyStoriesToAllSignalConnections = { session.updateStoryList(StoryStore.myStoryId, isBlockList: true, members: []) }
        a.toggleSignalConnectionsModal = { session.contactDialog = .signalConnections }
        a.setStoriesDisabled = { off in
            showingSettings = false
            session.setStoriesDisabled(off)
            if off { model.selectedTab = .chats }
        }
        return a
    }

    /// Groups in the story send list (upstream storySendMode Always).
    var groupStories: [GroupStoryInfo] {
        session.composable.filter { $0.kind == .group && $0.storySendMode == "Always" }.map {
            GroupStoryInfo(id: $0.id, title: $0.title, avatar: ConversationAvatarData(title: $0.title, conversationType: .group, color: $0.color),
                           membersCount: $0.membersCount)
        }
    }
}

/// StoryDetailsModal once the story's recipients are read.
struct StoryDetailsLoader: View {
    let screen: StoriesScreen
    let item: StoryFeedItem
    let onClose: () -> Void
    @State private var recipients: [StoryRecipientState]?

    var body: some View {
        let sender = screen.recipient(item.author, status: .sent, at: nil)
        StoryDetailsModal(sender: sender,
                          sendState: item.isOutgoing ? (recipients ?? []).map {
                              screen.recipient($0.serviceId, status: SendStatus(rawValue: $0.status) ?? .pending, at: $0.updatedAt)
                          } : nil,
                          timestamp: Date(milliseconds: item.sentAt), attachmentSize: item.media.map { Int($0.size) },
                          expirationTimestamp: Date(milliseconds: item.sentAt + 86_400_000), onClose: onClose,
                          onSaveAttachment: { screen.session.saveStory(item.id) })
            .task(id: item.id) { recipients = await screen.session.storyRecipients(item.id) }
    }
}

/// StoryViewsNRepliesModal: who viewed one of our stories, and a group story's replies (with
/// the reply composer).
struct StoryViewsNRepliesLoader: View {
    let screen: StoriesScreen
    let item: StoryFeedItem
    let target: StoryViewTarget
    let onClose: () -> Void
    @State private var views: [StoryDetailsRecipient] = []
    @State private var replies: [StoryReply] = []
    @State private var revision = 0

    var body: some View {
        let session = screen.session
        let isGroup = item.groupConversationId != nil
        StoryViewsNRepliesModal(authorTitle: screen.conversation(for: item.author).firstName ?? screen.conversation(for: item.author).title,
                                canReply: item.canReply, isGroup: isGroup, hasViewReceiptSetting: session.accountSettings.storyViewReceipts,
                                hasViewsCapability: item.isOutgoing, replies: replies, views: views, viewTarget: target, actions: {
            var a = StoryViewsNRepliesActions()
            a.onClose = onClose
            a.onReact = { emoji in
                session.replyToStory(item.id, emoji: emoji)
                if isGroup { revision += 1 } else { onClose() }
            }
            a.onReply = { text in
                session.replyToStory(item.id, body: text)
                if isGroup { revision += 1 } else { onClose() }
            }
            // A group story's replies: deleted here, or for everyone (`deleteGroupStoryReply…`).
            a.deleteGroupStoryReply = { id in
                session.deleteMessages([id], forEveryone: false) { revision += 1 }
            }
            a.deleteGroupStoryReplyForEveryone = { id in
                session.deleteMessages([id], forEveryone: true) { revision += 1 }
            }
            return a
        }())
        .task(id: "\(item.id)-\(revision)") {
            if revision > 0 { try? await Task.sleep(for: .milliseconds(300)) }    // the reply's row
            views = await session.storyRecipients(item.id).filter { $0.status == "Viewed" }.map {
                screen.recipient($0.serviceId, status: .viewed, at: $0.updatedAt)
            }
            replies = isGroup ? await session.storyReplies(item.id).map { r in
                let c = screen.conversation(for: r.author)
                var author = MessageProps.Author(id: r.author, title: c.title)
                author.isMe = r.author == session.ourAci
                author.color = c.color
                var reply = StoryReply(id: r.id, author: author, conversationId: item.groupConversationId ?? item.conversationId,
                                       body: r.emoji == nil ? r.body : nil, reactionEmoji: r.emoji, timestamp: Date(milliseconds: r.sentAt))
                reply.deletedForEveryone = r.deletedForEveryone
                return reply
            } : []
        }
    }
}

extension StoryViewerData {
    /// With the story's video playing (and whether it has sound to unmute).
    init(story: StoryViewData, group: StoryConversation?, distributionListName: String?, isMe: Bool, numStories: Int, currentIndex: Int,
         progress: Double, canReply: Bool, isGroupStory: Bool, isSent: Bool, hasViewReceiptSetting: Bool, viewCount: Int, isHidden: Bool,
         playing: StoriesScreen.StoryVideo?, unmuted: Bool) {
        self.init(story: story, group: group, distributionListName: distributionListName, isMe: isMe, numStories: numStories, currentIndex: currentIndex,
                  progress: progress, hasAudio: playing?.hasAudio ?? false, hasAllStoriesUnmuted: unmuted, canReply: canReply, isGroupStory: isGroupStory,
                  isSent: isSent, hasViewReceiptSetting: hasViewReceiptSetting, viewCount: viewCount, isHidden: isHidden)
        videoPlayer = playing?.player
    }
}
