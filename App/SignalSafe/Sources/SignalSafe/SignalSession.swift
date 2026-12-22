// The app on SignalCore (upstream background.preload.ts start-up + the conversations slice):
// open the encrypted database, resume the stored account or link this Mac by QR code, then
// keep the inbox and the open conversation's timeline live from the database and send through
// the messenger. Untrusted media goes to SignalMediaDecoder.xpc (MediaXPCClient).

#if os(macOS)
import AppKit
#else
import SignalSafeSystem
#endif
import Foundation
import GRDB
import LibSignalClient
import MediaXPCInterface
import MessageParsing
import Observation
import UniformTypeIdentifiers
import SignalCore
import SignalI18n
import SignalRingRTC
import SignalUI

@MainActor @Observable final class SignalSession {
    enum Phase: Equatable {
        case starting
        /// Install screen: the QR code (or its loading/error state).
        case linking(InstallScreenProvisioningURL)
        /// The code was scanned with another account than the one whose chats are here: they are
        /// deleted first, if the user agrees.
        case confirmDataDeletion
        /// The code was scanned: the link is being finished (InstallScreenLinkInProgressStep).
        case linkInProgress
        case linkError(InstallScreenError)
        /// Link and sync: the primary's message history being prepared, downloaded and
        /// imported (and an error or a cancel on the way).
        case syncing(InstallScreenBackupStep, InstallScreenBackupError?)
        /// The database could not be opened (upstream: the database-error dialog).
        case failed(String)
        case ready
        /// "Delete all data" running (ClearingData), then the app starts afresh.
        case deletingData
    }

    /// `SIGNALSAFE_ENV=staging` (or the `signalEnvironment` default) selects staging; each
    /// environment has its own folder and database key.
    static var environment: SignalEnvironment {
        let raw = ProcessInfo.processInfo.environment["SIGNALSAFE_ENV"] ?? UserDefaults.standard.string(forKey: "signalEnvironment")
        return raw == "staging" ? .staging : .production
    }

    /// Upstream getUserAgent: `Signal-Desktop/<version> macOS <release>`. The chat server
    /// gates clients by this string; we report the upstream release this port tracks.
    /// The Signal-Desktop version this port presents (user agent, version-gated remote config).
    static let desktopVersion = SignalClient.desktopVersion

    static var userAgent: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "Signal-Desktop/\(desktopVersion) macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    let environment = SignalSession.environment
    private(set) var phase: Phase = .starting
    private(set) var conversations: [ConversationSummary] = []
    private(set) var messages: [TimelineMessage] = []
    private(set) var contacts: [String: ContactInfo] = [:]
    /// The Stories tab: unexpired stories (newest first) and the distribution lists.
    private(set) var stories: [StoryFeedItem] = []
    /// Story videos play with sound (`hasAllStoriesUnmuted`; off at launch, as upstream).
    var hasAllStoriesUnmuted = false
    /// Stories to open from a chat or a contact (StoryActions.swift).
    var userStoriesRequest: UserStoriesRequest?
    private(set) var storyLists: [StoryDistributionLists.List] = []
    private var storiesTask: Task<Void, Never>?
    /// Chat folders (the left pane's folder bar) and the selected one (nil: All chats).
    private(set) var chatFolders: [SignalCore.ChatFolder] = []
    var selectedChatFolderId: String?
    private var foldersTask: Task<Void, Never>?
    /// The left pane's archive view (More actions → Archived chats).
    var isShowingArchive = false
    /// Notification profiles (the More actions submenu), live.
    var notificationProfiles = NotificationProfilesMenuState(profiles: [], activeProfileId: nil, enabledOverrideEndsAt: nil)
    private var profilesTask: Task<Void, Never>?
    /// Settings → Notifications, and Settings → Privacy → Blocked (conversation ids).
    @ObservationIgnored var retireNotifications: () -> Void = {}
    private(set) var notificationSettings = SignalCore.NotificationSettings() {
        didSet { if oldValue != notificationSettings { retireNotifications() } }
    }
    private(set) var blockedConversationIds: [String] = []
    private var notificationSettingsTask: Task<Void, Never>?
    private var blockedTask: Task<Void, Never>?
    private var storyListsTask: Task<Void, Never>?
    /// Account-wide settings (Preferences), live.
    private(set) var accountSettings = AccountSettings()
    private var settingsTask: Task<Void, Never>?
    private(set) var ourAci: String?
    var selectedConversationId: String? {
        didSet {
            if selectedConversationId != oldValue {
                thawAnimations()
                observeTimeline(leaving: oldValue)
                // `throttledGetProfiles`: the members' names, abouts and photos, refetched.
                if let id = selectedConversationId, let profiles = session?.profiles {
                    Task.detached(priority: .utility) { await profiles.refreshOnOpen(conversationId: id) }
                }
            }
        }
    }
    var draft = "" {
        didSet {
            if draft != oldValue {
                maybeGrabLinkPreview()
                // A restored draft going in is not typing.
                if draft == restoredDraftText { return }
                restoredDraftText = nil
                draftChangedForTyping()
                scheduleDraftSave()
            }
        }
    }
    /// The open chat's saved draft as the composer shows it, while it is going in.
    @ObservationIgnored var restoredDraftText: String?
    @ObservationIgnored var draftSaveTask: Task<Void, Never>?
    /// Paging: how many of the newest messages the timeline loads, whether that is all of them,
    /// and whether a larger page is on its way.
    @ObservationIgnored var timelineLimit = SignalSession.timelinePage
    private(set) var haveOldest = true
    private(set) var isLoadingOlder = false
    static let timelinePage = 100
    /// The "unread messages" divider: the oldest message unread when the chat opened, and how
    /// many were unread (upstream's oldestUnseen / totalUnseen, fixed while the chat is open).
    private(set) var unreadMarker: UnseenSummary?
    /// Who is typing where (conversation → sender → since), and their expiry timers.
    var typing: [String: [String: Date]] = [:]
    @ObservationIgnored var typingExpiry: [String: Task<Void, Never>] = [:]
    /// Our own indicator: where "started" was last sent, when, and the idle timer.
    @ObservationIgnored var typingSentTo: String?
    @ObservationIgnored var typingSentAt: Date?
    @ObservationIgnored var typingIdleTask: Task<Void, Never>?
    /// The composer's link preview (upstream's `linkPreviews` duck and LinkPreview service): the
    /// link being previewed and, once fetched, the preview and its decoded image.
    var linkPreview: ComposerLinkPreview?
    /// Links whose preview was closed or failed (`excludedPreviewUrls`), until the next send.
    var linkPreviewExcluded: Set<String> = []
    var linkPreviewTask: Task<Void, Never>?
    /// The text story creator's preview (LinkPreviews.swift), apart from the composer's.
    var storyLinkPreview: ComposerLinkPreview?
    var storyLinkPreviewExcluded: Set<String> = []
    @ObservationIgnored var storyLinkPreviewTask: Task<Void, Never>?
    @ObservationIgnored var storyLinkPreviewDebounce: Task<Void, Never>?
    var linkPreviewDebounce: Task<Void, Never>?
    /// Previews are fetched by SignalLinkPreviewFetcher.xpc (straight from the site, as upstream
    /// Desktop does), which has the page parsed by SignalLinkPreviewParser.xpc: the app only
    /// brokers the connection between them and gets validated fields and image bytes back.
    let linkPreviewFetcher = LinkPreviewFetcherClient()
    /// The strings a preview carries (in our language), set by the conversation pane.
    var linkPreviewStrings: LinkPreviewStrings?
    /// Calls (Calls.swift): the service, the call on screen, an incoming ring, our audio/video,
    /// picture-in-picture, the camera and its preview.
    var calling: CallingService?
    @ObservationIgnored var callingStartupTask: Task<Void, Never>?
    var activeCall: ActiveCallState?
    var ringingCall: (conversationId: String, isVideo: Bool, callId: UInt64)?
    /// A group call ringing us (CallsExtras.swift): its ring and who rang.
    var ringingGroupCall: (conversationId: String, ringId: Int64, ringerAci: String, members: [String])?
    /// The active group call's synced state the screen shows (CallsExtras.swift), reset with each
    /// call: the lobby's peek, raised hands, reactions, the lower-hand hint, remote mutes.
    var callPeek: (conversationId: String, info: PeekInfo?)?
    /// The last peek of each group chat's call (upstream `callsByConversation` peekInfo).
    var groupCallPeeks: [String: PeekInfo] = [:]
    @ObservationIgnored var lastGroupCallPeek: [String: Date] = [:]
    var callRaisedHands: [UInt32] = []
    var callReactions: [CallReaction] = []
    var callSuggestLowerHand = false
    var callMutedBy: UInt32?
    var callObservedRemoteMute: ObservedRemoteMute?
    @ObservationIgnored var callReactionsModel: CallReactionsModel?
    @ObservationIgnored var callButtonToasts: CallingButtonToasts?
    var callLocalAudio = true
    var callLocalVideo = false
    var callPip = false
    /// The call to start once the current one is left (ConfirmLeaveCallModal).
    var confirmLeaveCall: PendingCallStart?
    @ObservationIgnored var camera: (any CallCamera)?
    @ObservationIgnored var cameraSends = false
    /// Starts and stops the camera to match `cameraWanted`, rechecking after every wait.
    @ObservationIgnored var cameraControl: CaptureReconciler?
    /// Bumped by `releaseCallMedia()` (every way a call ends): call setup and screen-share
    /// starts still waiting note it when they begin and give up if it changed.
    @ObservationIgnored var callGeneration: UInt64 = 0
    var callSetupTask: Task<Void, Never>?
    /// From pressing Join until a call link connects or the server asks for admin approval.
    var callLinkJoinTimeoutTask: Task<Void, Never>?
    #if SEREIN_CALL_TEST_PEER
    /// The local RingRTC test peer (LocalCallTestPeer.swift): QA and debug builds only.
    @ObservationIgnored let callTestPeer = LocalCallTestPeerModel()
    #endif
    /// The current screen share's token (nil: none). Each share gets a new one; its frame and
    /// stop callbacks carry it, so an old stream's late frame or error cannot reach a newer
    /// share or call (a call generation alone does not tell two shares in one call apart).
    @ObservationIgnored var screenShareToken: UInt64?
    @ObservationIgnored var lastScreenShareToken: UInt64 = 0
    /// Tests: the calling service and ScreenCaptureKit the call lifecycle talks to (`callControl`).
    @ObservationIgnored var callControlOverride: (any CallControl)?
    @ObservationIgnored var screenShareBackend = ScreenShareBackend.system
    /// Tests: the camera device (`CameraBackend`) and where the call lifecycle's tasks start.
    @ObservationIgnored var cameraBackend = CameraBackend.system
    @ObservationIgnored var mainTasks = MainTasks.system
    var preferredCameraId: String?
    var preferredMicrophoneId: String?
    var preferredSpeakerId: String?
    var callDevices = CallDevices()
    @ObservationIgnored let callLocalVideoModel = LocalVideoModel()
    @ObservationIgnored var groupVideoSources: [String: GroupCallVideo] = [:]
    @ObservationIgnored var directVideo: DirectCallVideo?
    var callHistory: [CallHistoryStore.Group] = []
    @ObservationIgnored var callHistoryTask: Task<Void, Never>?
    /// Call links (ours and joined), live; the call link modal on screen.
    var callLinks: [CallLinkRecord] = []
    @ObservationIgnored var callLinksTask: Task<Void, Never>?
    var callLinkModal: CallLinkModal?
    /// A signal.group link's join dialog (GroupLinkJoin.swift).
    var groupJoin: GroupJoinPrompt?
    var isCreatingCallLink = false
    /// Text to send to chats the user picks (the forward dialog), e.g. a shared call link.
    var shareText: String?
    /// Sharing presenting: the ScreenCaptureKit sources to pick from, and the capture running.
    var presentingSources: [PresentableSource]?
    @ObservationIgnored var screenCapture: ScreenShareCapture?
    #if os(Linux)
    @ObservationIgnored var ringtone: AudioPlaybackEngine?
    #else
    @ObservationIgnored var ringtone: NSSound?
    #endif
    /// The voice note being recorded (VoiceRecorder.swift), and its engine, samples and task.
    var recording: VoiceRecording?
    @ObservationIgnored var recorderTask: Task<Void, Never>?
    /// The live composer's rich text (mentions, styles) and its "@query" (MentionSuggestions).
    @ObservationIgnored let composer = ComposerController()
    var mentionQuery: String?
    /// Which message text holds the mouse selection (one at a time).
    @ObservationIgnored let textSelection = TextSelectionCenter()
    /// The video playing in its bubble (one at a time), by message.
    var inlineVideo: (messageId: String, player: VideoPlaybackEngine, path: String)?
    /// A chat's avatar shown large (AvatarLightbox), by conversation.
    var avatarLightboxFor: String?
    /// The poll dialog (PollCreateModal) is open.
    var isCreatingPoll = false
    /// The message whose edit history is shown (EditHistoryMessagesModal).
    var editHistoryMessageId: String?
    /// How much of a long message body is shown, by message, after "Read more"
    /// (upstream `messageExpanded`: `displayLimit` in the conversation state).
    var messageDisplayLimits: [String: Int] = [:]
    /// ⌘⇧E: the message whose reaction picker to toggle, and a counter so each press counts.
    var reactionPickerMessageId: String?
    var reactionPickerCount = 0
    /// The toast over the left pane (ToastManager), until it times out or is closed.
    var toast: ToastType?
    /// Audio playback (VoiceNotes.swift): the playing (or paused) message, its play head.
    var activeAudioMessageId: String?
    var activeAudioPath: String?
    /// The playing message's sender (nil: ours), for the mini-player's title.
    var activeAudioAuthor: String?
    var audioPlaying = false
    var audioTime: Double = 0
    var audioRate: Double = 1
    @ObservationIgnored var audioEngine: AudioPlaybackEngine?
    @ObservationIgnored var audioClockTask: Task<Void, Never>?
    @ObservationIgnored let audioWaveforms = ObservedCache<AudioWaveform>()
    @ObservationIgnored var audioWaveformLoading: Set<String> = []
    /// The reply being composed: the message the composer quotes.
    var quotedMessageId: String? {
        didSet { if quotedMessageId != detachedQuote?.messageId { detachedQuote = nil } }
    }
    /// The quote when its message may not be in this chat's loaded timeline: a direct reply's
    /// group message, or the saved draft's quote restored when the chat opened.
    var detachedQuote: TimelineQuote?
    /// Saves of the draft's quote, in order.
    @ObservationIgnored var quoteSaveTask: Task<Void, Never>?
    var privateReplySendEnabled = false
    /// The sent message being edited (the composer holds its new text).
    var editingMessageId: String?
    /// Select mode: the selected messages, in timeline order (nil: not selecting).
    var selectedMessageIds: [String]?
    /// The open message dialogs (delete, pin) and the message-details panel.
    var deleteRequest: DeleteMessagesRequest?
    var pinRequest: PinMessageRequest?
    var messageDetailId: String? { didSet { if messageDetailId != oldValue { observeMessageDetail() } } }
    var messageDetail: MessageDeliveryDetail?
    var messageDetailTask: Task<Void, Never>?
    /// The open conversation's pinned messages (newest first) and the one the bar shows.
    var pins: [PinnedMessageSummary] = []
    var currentPinIndex: Int?
    var pinsTask: Task<Void, Never>?
    /// A scroll request for the timeline (a pin's or a quote's message), bumped per request.
    var scrollToMessageId: String?
    var scrollCounter = 0
    /// The Fun picker's installed sticker packs (live) and decoded sticker images.
    var stickerPacks: [StickerPackSummary] = []
    /// Key transparency in the safety-number screens (SmartSafetyNumberViewer): whether it is
    /// on (account setting, remote config), and each contact's check.
    var keyTransparencyEnabled = false
    var keyTransparencyStatus: [String: KeyTransparencyStatus] = [:]
    /// The composer's view-once toggle (`isViewOnce`); it applies only while the draft is eligible.
    var draftViewOnce = false
    /// The sticker manager's state (installed, received, blessed, known; recents, favourites).
    var stickerState: StickerManagerState?
    /// `desktop.stickerFavorites.prod` (isFavoriteStickersEnabled).
    var favoriteStickersEnabled = false
    /// The sticker pack preview on screen (`showStickerPackPreview`): its id and key.
    var stickerPackPreview: (id: String, key: String)?
    /// `desktop.shareContact.prod` (isShareContactEnabled).
    var shareContactEnabled = false
    /// `desktop.stickerPackHiding.prod` (isHidingStickerPacksEnabled).
    var hidingStickerPacksEnabled = false
    /// Admins may end a group for everyone (upstream's version-gated `desktop.groupTerminate.send`).
    var terminateGroupEnabled = false
    /// Admins may have a removed member's, or an ended group's, messages deleted
    /// (`desktop.groupSuperRemove.send`).
    var groupSuperRemoveEnabled = false
    /// Muting others in a group call (`desktop.remoteMute.send`).
    var remoteMuteSendEnabled = false
    /// The call slot (demux id) of the person whose ContactModal was opened from a call's
    /// participant list (upstream's `activeCallDemuxId`).
    var contactModalCallDemuxId: UInt32?
    /// The share-contact dialog's contacts while it is open, and the chat it shares into.
    var shareContactCandidates: [ShareContactCandidateInfo]?
    var shareContactRecipient: (id: String, title: String)?
    @ObservationIgnored var shareContactPicked: String?
    /// The message whose shared contact the "ContactDetail" panel shows.
    var sharedContactMessage: TimelineMessage?
    @ObservationIgnored let stickerImages = ObservedCache<RGBAImage>()
    @ObservationIgnored var stickerLoading: Set<String> = []
    /// Looping players of the timeline's GIFs, by attachment path (the newest few kept).
    @ObservationIgnored let gifPlayers = ObservedCache<VideoPlaybackEngine>()
    @ObservationIgnored var gifOrder: [String] = []
    @ObservationIgnored var gifLoading: Set<String> = []
    /// The open chat's details (header, details panel), live.
    var details: ConversationDetailsInfo?
    var detailsTask: Task<Void, Never>?
    /// The conversation panels pushed over the chat (upstream PanelType names), top last.
    var panels: [String] = []
    /// The open ContactModal (a member's service id).
    var contactModalId: String? {
        didSet { if contactModalId == nil { contactModalCallDemuxId = nil } }
    }
    /// ContactSurfaces.swift: AboutContactModal's contact (live), the smaller dialogs opened
    /// from a contact (connections, name warning, note, safety tips, nickname, add to a group,
    /// their avatar), and "Add to a group"'s groups.
    var aboutContact: ContactAboutInfo?
    @ObservationIgnored var aboutContactTask: Task<Void, Never>?
    var contactDialog: ContactDialog?
    var addToGroupCandidates: [AddUserToAnotherGroupCandidate] = []
    /// The nickname editor's contact (their saved nickname and note).
    var nicknameContact: ContactAboutInfo?
    /// Search (the left pane): the term, the chat it is limited to (the header's 🔍), results.
    var searchTerm = ""
    var searchConversationId: String?
    var searchHits: [MessageSearchHit] = []
    /// The search input's unread filter (`filterByUnread`): only unread chats, unmuted.
    var filterByUnread = false
    var searchTask: Task<Void, Never>?
    /// A message to scroll to once its chat's timeline has loaded (a search result).
    var pendingScrollMessageId: String?
    /// The custom-duration dialogs: the chat they are for.
    var customTimerFor: String?
    /// ContactSpoofingReviewDialog: the people it shows, while it is open.
    var nameCollisionReview: [ContactSpoofingCandidate]?
    var customMuteFor: String?
    /// AddGroupMembersModal / EditConversationAttributesModal, and their request state.
    var isAddingMembers = false
    var addMembersState = RequestState.inactive
    var isEditingGroup = false
    /// The edit dialog opens on its avatar editor (the details' avatar was clicked).
    var editGroupStartsWithAvatar = false
    var editGroupState = RequestState.inactive
    /// The photo picked for the group's avatar (its bytes, re-encoded by the media service on save).
    var pendingGroupPhoto: (data: Data, contentType: String)?
    /// Chat colours (live) and the open chat's own colour; the open custom-colour editor.
    var chatColors = ChatColorsState(customColors: [], defaultColor: nil)
    var conversationColor: ChatBubbleColor?
    var chatColorsTask: Task<Void, Never>?
    var conversationColorTask: Task<Void, Never>?
    var customColorEditor: CustomColorEditing?
    /// The messages being forwarded, as they were when the dialog opened.
    var forwardSources: [TimelineMessage]?
    /// Compose's sub-screens (new group, find by username / phone number) and their state.
    var composeMode = ComposeMode.compose
    /// The new group's chosen members and its one-time size dialogs (`toggleConversationInChooseMembers`).
    var groupAddition = GroupAddition()
    var groupSelection: [String] {
        get { groupAddition.selectedConversationIds }
        set { groupAddition.selectedConversationIds = newValue }
    }
    /// `getGroupSizeRecommendedLimit` / `getGroupSizeHardLimit` (remote config).
    var groupSizeRecommendedLimit = 151
    var groupSizeHardLimit = 1001
    /// New-group members found by number or username (ComposeActions.swift), and the lookup running.
    var groupLookups: [GroupLookup] = []
    var groupLookupFetching: String?
    var newGroupName = ""
    var newGroupTimer = 0
    /// The new group's avatar (AvatarEditor's result; a photo's bytes are in `newGroupPhoto`).
    var newGroupAvatar: AvatarData?
    /// Its preview pixels (a photo's, or the preset drawn once).
    var newGroupAvatarPreview: RGBAImage?
    var newGroupPhoto: (data: Data, contentType: String)?
    var isEditingNewGroupAvatar = false
    /// Find by phone number: the chosen country (`composeSelectedRegion`), and its chooser.
    var composeSelectedRegion: String?
    var isChoosingCountry = false
    var isCreatingGroup = false
    var isLookingUp = false
    /// A lookup's "not a Signal user" (or invalid) message.
    var composeError: ComposeError?
    /// AllMedia: the chat's attachments, live while the panel is open.
    var mediaItems: [ConversationMediaItem] = []
    var mediaTask: Task<Void, Never>?
    var stickersTask: Task<Void, Never>?
    @ObservationIgnored var recentGifsTask: Task<Void, Never>?
    @ObservationIgnored var preferredReactionsTask: Task<Void, Never>?
    /// The GIF picker's recents (`recentGifs`).
    var recentGifs: [RecentGif] = []
    /// The reaction picker's six emoji (`preferredReactionEmoji`, else the defaults).
    var preferredReactions: [String] = ReactionEmoji.defaultPreferred
    /// The customize-reactions dialog (PreferredReactions.swift).
    var customizingReactions: PreferredReactionsDraft?
    /// UsernameEditor's state (UsernameEditing.swift).
    var usernameEditing = UsernameEditing()
    @ObservationIgnored var usernameReserveTask: Task<Void, Never>?
    /// UsernameOnboardingModal, from the onboarding banner's "Learn more".
    var usernameOnboardingOpen = false
    /// The profile editor's page (the onboarding dialog opens the username editor in it).
    var profileEditorPage: ProfileEditorPage = .none
    /// Server alerts (idle primary device) and the critical one's dialog (Announcements.swift).
    var serverAlerts: [SignalCore.ServerAlert: ServerAlertInfo] = [:]
    var criticalIdleModalOpen = false
    @ObservationIgnored var criticalModalTask: Task<Void, Never>?
    /// The key transparency self-check started failing (`showKeyTransparencyErrorDialog`).
    var keyTransparencyErrorOpen = false
    /// The remote megaphones to show, first first.
    var megaphones: [RemoteMegaphoneRecord] = []
    @ObservationIgnored var announcementsTask: Task<Void, Never>?
    /// Left pane compose mode (the ✏️ button): the composable contacts and groups, live.
    private(set) var isComposing = false
    var composeSearch = ""
    private(set) var composable: [ConversationSummary] = []
    private var composeTask: Task<Void, Never>?
    /// A conversation opened from compose that is not in the inbox yet (no messages).
    var opened: ConversationSummary?
    var onEvent: ((ReceiveEvent, SignalSession) -> Void)?

    private var client: SignalClient?
    /// Reconnects at once on wake and network changes (Connectivity.swift).
    @ObservationIgnored private var connectivity: ConnectivityMonitor?
    var clientDatabase: SignalDatabase? { client?.database }

    /// Quitting: the client's background work finishes (or `timeout` passes).
    func shutdownClient(timeout: Duration) async {
        closeViewOnce()
        guard let client else { return }
        await Self.waitForQuit(timeout: timeout) { await client.shutdown() }
    }

    /// Process termination only. A timeout does not grant permission to reuse
    /// the database. Leave shutdown running even if the UI stops waiting.
    static func waitForQuit(timeout: Duration, drain: @escaping @Sendable () async -> Void) async {
        let (events, completion) = AsyncStream<Void>.makeStream()
        Task { await drain(); completion.finish() }
        let timer = Task {
            try? await Task.sleep(for: timeout)
            completion.finish()
        }
        defer { timer.cancel() }
        for await _ in events {}
    }
    var signalClient: SignalClient? { client }
    /// The Fun picker's GIFs: SignalGifSearch.xpc talks to Giphy through Signal's content proxy
    /// and decodes its JSON; the app gets validated results and MP4 bytes (for the decoder).
    let gifSearch = GifSearchClient()
    var giphy: (any GifSearching)? { client.map { _ in gifSearch } }
    /// The sandboxed decoder (SignalMediaDecoder.xpc); shared with SignalClient.
    let media = MediaXPCClient()
    /// Decoded attachment pixels for the timeline, by local attachment path.
    @ObservationIgnored let images = ObservedCache<RGBAImage>()
    @ObservationIgnored private var loadingImages: Set<String> = []
    @ObservationIgnored var imagePaths: [String: String] = [:]
    /// The animated images in `images`, oldest first, with their bytes: together at most
    /// `animationCacheBytes`. Past that the oldest are kept as their first frame
    /// (`frozenAnimations`) until another conversation opens, so a view whose animation was
    /// dropped does not decode it again at once (and push out another).
    @ObservationIgnored var animations: [(key: String, bytes: Int)] = []
    @ObservationIgnored var frozenAnimations: Set<String> = []
    static let animationCacheBytes = 256 << 20
    @ObservationIgnored var mediaAvailabilityTask: Task<Void, Never>?
    @ObservationIgnored var mediaExpiryTask: Task<Void, Never>?
    @ObservationIgnored var mediaObservationGeneration: UInt64 = 0
    @ObservationIgnored var inlineVideoGeneration: UInt64 = 0
    /// The open Lightbox (MediaViewer).
    var lightbox: LightboxState?
    /// View-once media being viewed (ViewOnce.swift): already erased, shown from memory.
    var viewOnceViewer: ViewOnceViewer?
    @ObservationIgnored var viewOnceOpening: (id: UUID, task: Task<Void, Never>)?
    @ObservationIgnored var viewOnceRemovalTask: Task<Void, Never>?
    var signalSession: SignalClient.Session? { session }

    /// This device was unlinked from the phone, and how far linking it again has been asked for.
    private(set) var isUnlinked = false
    enum RelinkStep { case maybeTransfer, confirmDeletion }
    var relinkStep: RelinkStep?
    /// Largest side of a decoded timeline image (the bubble is at most ~ 480 pt wide at 2×).
    static let displayMaxDimension = 1024
    private(set) var session: SignalClient.Session? {
        willSet { closeViewOnce(); retireNotifications() }
    }
    private var inboxTask: Task<Void, Never>?
    private var contactsTask: Task<Void, Never>?
    private var timelineTask: Task<Void, Never>?
    /// The open chat's unseen notices last marked seen (each set is marked once).
    private var markedSeenNotices: Set<String> = []
    /// The open chat's unread messages and mentions (the Timeline's scroll-down buttons).
    var unreadCounts = ConversationQueries.UnreadCounts(unread: 0, mentions: 0)
    @ObservationIgnored private var unreadCountsTask: Task<Void, Never>?
    /// The newest message seen on screen in the open chat (its `received_at`).
    @ObservationIgnored private var newestVisibleReceivedAt: Int64?
    private var eventsTask: Task<Void, Never>?
    private var identityStopsTask: Task<Void, Never>?
    /// The open safety-number review (IdentityReview.swift).
    var identityReview: IdentityReview?
    /// The open safety-number viewer for one contact.
    var safetyNumberSheet: SafetyNumberSheet?
    private var linkTask: Task<Void, Never>?
    /// The running link and sync's cancel / retry (upstream's installer actions).
    private var syncControl = LinkAndSyncControl()
    /// A link and sync is running in SignalCore (it takes cancel / retry through `syncControl`
    /// and throws when cancelled); otherwise a failure before it began (no connection) is shown.
    private var syncRunning = false
    /// The running one waits for the user's choice after a failure.
    private var syncAwaitsChoice = false
    /// The database key's store (the Keychain, or a mock's in-memory key), for "Delete all data".
    @ObservationIgnored private var databaseKeys: (any DatabaseKeyStore)?

    var isStaging: Bool { environment == .staging }

    /// Development only: `SIGNALSAFE_MOCK_READY=<file>` runs against a local
    /// @signalapp/mock-server (Tools/run-app-mock.py), in a throwaway folder with an in-memory
    /// database key; the provisioning URL is written to `<file>.url` for the driver to scan.
    nonisolated static let mockReadyPath = ProcessInfo.processInfo.environment["SIGNALSAFE_MOCK_READY"]

    struct MockReady: Decodable {
        var port: UInt16
        var certificateAuthority: String
        var serverTrustRoots: [String]
        var serverPublicParams: String
        var genericServerPublicParams: String
        var backupServerPublicParams: String?
    }

    struct EphemeralKeyStore: DatabaseKeyStore {
        let key = Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })
        func loadOrCreateKey() throws -> Data { key }
        func deleteKey() throws {}
    }

    static func mockClient(_ path: String, media: MediaXPCClient, keys: EphemeralKeyStore = EphemeralKeyStore()) throws -> SignalClient {
        let ready = try JSONDecoder().decode(MockReady.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        let pem = ready.certificateAuthority.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
        guard let ca = Data(base64Encoded: pem), let spp = Data(base64Encoded: ready.serverPublicParams),
              let gspp = Data(base64Encoded: ready.genericServerPublicParams) else { throw InstallError() }
        let roots = try ready.serverTrustRoots.map { b64 -> PublicKey in
            guard let d = Data(base64Encoded: b64) else { throw InstallError() }
            return try PublicKey(d)
        }
        let config = SignalClient.Config(net: Net.localTestServer(userAgent: userAgent, chatPort: ready.port, rootCertificateDer: ca),
                                         endpoints: .mockServer(port: Int(ready.port), rootCertificateDER: ca), trustRoots: roots,
                                         serverPublicParams: spp, genericServerPublicParams: gspp,
                                         backupServerPublicParams: ready.backupServerPublicParams.flatMap { Data(base64Encoded: $0) })
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SignalSafe-mock-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try SignalClient(config: config, directory: folder, keyStore: keys, media: media, parser: XPCMessageParser())
    }

    func start() {
        connectComposer()
        guard client == nil else { return }
        if Self.tracing { SignalClient.diagnostics.withLock { $0 = { Self.trace($0) } } }
        if let path = Self.mockReadyPath {
            do {
                let keys = EphemeralKeyStore()
                databaseKeys = keys
                let client = try Self.mockClient(path, media: media, keys: keys)
                self.client = client
                observeInbox(client.database)
            } catch {
                phase = .failed("mock server: \(error)")
                return
            }
            Task { await resumeOrLink() }
            return
        }
        do {
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            let folder = support.appendingPathComponent(isStaging ? "signal-safe-staging" : "signal-safe", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let keys = KeychainDatabaseKeyStore(account: isStaging ? "sqlcipher-key-staging" : "sqlcipher-key")
            databaseKeys = keys
            let client = try SignalClient(config: try .signal(environment, userAgent: Self.userAgent), directory: folder, keyStore: keys,
                                          media: media, parser: XPCMessageParser())
            self.client = client
            observeInbox(client.database)
        } catch {
            phase = .failed(String(describing: error))
            return
        }
        Task { await resumeOrLink() }
    }

    private func resumeOrLink() async {
        guard let client else { return }
        await client.setOnUnlinking { [weak self] owner in
            Task { @MainActor in
                guard let self, self.session?.messenger === owner else { return }
                self.session = nil
            }
        }
        await client.setOnUnlinked { [weak self] in Task { @MainActor in self?.wasUnlinked() } }
        // Unlinked in an earlier run: the chats, with the banner that offers to link again.
        if await client.isUnlinked() { return wasUnlinked() }
        let pendingSync = await client.isLinkAndSyncPending()
        if pendingSync { phase = .syncing(.waitForBackup, nil) }
        syncControl = LinkAndSyncControl()
        syncRunning = pendingSync
        defer { syncRunning = false }
        do {
            if let session = try await client.resume(onSync: syncProgress(), control: syncControl) {
                Self.trace("resumed stored account, device \(session.account.deviceId)")
                becameReady(session, client: client)
                // The primary never answered the link-time sync request: ask again.
                if (try? await client.database.pool.read({ try ConversationQueries.contacts($0) }))?.isEmpty ?? true {
                    do {
                        try await session.messenger.requestSync()
                        Self.trace("sync requests re-sent (no contacts yet)")
                    } catch {
                        Self.trace("sync request failed: \(error)")
                    }
                }
                return
            }
        } catch LinkAndSyncError.canceled, LinkAndSyncError.relinkRequested {
            // Cancelled, or given up after an error (upstream: unlink and delete all data).
            Self.trace("link and sync: unlinking")
            deleteAllData()
            return
        } catch {
            if await client.isUnlinked() { return wasUnlinked() }
            // History still to come but no connection: the retriable error (Retry runs this again).
            if pendingSync {
                Self.trace("link and sync could not go on: \(error)")
                syncAwaitsChoice = false
                if case .syncing(let step, _) = phase { phase = .syncing(step, .retriable) } else { phase = .syncing(.waitForBackup, .retriable) }
                return
            }
            // Stored account but no connection (offline, deregistered): keep the account and
            // show the inbox; SocketManager keeps reconnecting.
            if (try? await client.storedAccount()) != nil { phase = .ready; return }
        }
        if await client.isUnlinked() { return wasUnlinked() }
        link()
    }

    /// The phone unlinked this device (SignalCore has ended the session and cleared the old
    /// keys): the chats stay readable, under the "Unlinked" banner (DialogRelink).
    func wasUnlinked() {
        switch phase {
        case .linking, .linkInProgress, .confirmDataDeletion, .deletingData: return     // linking again already
        default: break
        }
        Self.trace("this device was unlinked")
        if activeCall != nil { hangUp() }
        calling = nil
        connectivity?.stop()
        connectivity = nil
        for task in [eventsTask, identityStopsTask, announcementsTask] { task?.cancel() }
        session = nil
        isUnlinked = true
        phase = .ready
    }

    /// MaybeTransferModal "Don't transfer" (`relinkDevice`): the QR code again, keeping the chats.
    func relink() {
        relinkStep = nil
        link()
    }

    /// The install screen's link-and-sync progress, from SignalCore's (counts only: what the
    /// history holds never goes to the log).
    private func syncProgress() -> @Sendable (LinkAndSyncProgress) -> Void {
        { progress in
            Task { @MainActor in
                var (step, error): (InstallScreenBackupStep, InstallScreenBackupError?) = (.waitForBackup, nil)
                if case .syncing(let s, let e) = self.phase { (step, error) = (s, e) }
                switch progress {
                case .waiting: (step, error) = (.waitForBackup, nil)
                case .downloading(let done, let total): (step, error) = (.download(currentBytes: done, totalBytes: total), nil)
                case .importing(let done, let total): (step, error) = (.process(currentBytes: done, totalBytes: total), nil)
                case .finished(let r):
                    Self.trace("link and sync: \(r.messages) messages, \(r.frameErrors) frame errors")
                    return
                case .skipped:
                    Self.trace("link and sync: the primary sent no history")
                    return
                case .failed(let failure):
                    Self.trace("link and sync failed (\(failure))")
                    self.syncAwaitsChoice = true
                    error = switch failure {
                    case .retriable: .retriable
                    case .fatal: .fatal
                    case .unsupportedVersion: .unsupportedVersion
                    }
                case .canceled: error = .canceled
                }
                // A cancel already shown stays (the transfer may still report a last step).
                if case .syncing(_, .canceled) = self.phase, error != .canceled { error = .canceled }
                self.phase = .syncing(step, error)
            }
        }
    }

    /// The install screen's Cancel (confirmed) and Retry.
    func cancelSync() {
        guard case .syncing(let step, _) = phase else { return }
        phase = .syncing(step, .canceled)
        // A running transfer throws once cancelled, and the device is unlinked then; one that
        // failed before it began has nothing to throw.
        if syncRunning { syncControl.cancel() } else { deleteAllData() }
    }

    func retrySync() {
        guard case .syncing(let step, _) = phase else { return }
        phase = .syncing(step, nil)
        if syncAwaitsChoice {
            syncAwaitsChoice = false
            syncControl.retry()
        } else {
            Task { await resumeOrLink() }
        }
    }

    /// Settings → General → "Delete all data" (`doDeleteAllData`, upstream deleteAllData for a
    /// linked device): this device unlinked, the account's data and database key deleted, then
    /// the app relaunched to the install screen.
    func deleteAllData() {
        guard let client, let keys = databaseKeys, phase != .deletingData else { return }
        closeViewOnce()
        retireNotifications()
        phase = .deletingData
        if activeCall != nil { hangUp() }
        Task {
            await client.deleteAllData(keyStore: keys)
            Self.trace("deleted all data; relaunching")
            DesktopActions.relaunch(self)
        }
    }

    /// Install screen: request a provisioning URL and wait for the phone to scan it.
    func link() {
        guard let client else { return }
        linkTask?.cancel()
        phase = .linking(.loading)
        let name = Host.current().localizedName ?? "Mac"
        syncControl = LinkAndSyncControl()
        let control = syncControl
        syncRunning = true
        linkTask = Task {
            defer { syncRunning = false }
            do {
                Self.trace("link: requesting provisioning URL")
                _ = try await client.link(deviceName: name, onURL: { url in
                    Self.trace("link: QR code shown")
                    if let path = Self.mockReadyPath { try? Data(url.utf8).write(to: URL(fileURLWithPath: path + ".url")) }
                    Task { @MainActor in self.phase = .linking(.loaded(url)) }
                }, onScanned: {
                    Self.trace("link: code scanned")
                    Task { @MainActor in if case .linking = self.phase { self.phase = .linkInProgress } }
                }, onSync: syncProgress(), control: control)
                guard let session = await client.session else { throw InstallError() }
                Self.trace("link: linked as device \(session.account.deviceId)")
                becameReady(session, client: client)
                // Upstream after linking: ask the primary for contacts, blocked list,
                // configuration and keys (the storage sync runs in becameReady). History, when
                // the primary sent it, was imported before the session started.
                do {
                    try await session.messenger.requestSync()
                    Self.trace("sync requests sent")
                } catch {
                    Self.trace("sync request failed: \(error)")
                }
            } catch is CancellationError {
            } catch LinkError.differentAccount {
                phase = .confirmDataDeletion
            } catch let e as LinkAndSyncError where e == .relinkRequested || e == .canceled {
                // Upstream: cancelled, given up after an error, or the primary asked to link
                // again (RelinkRequestedError): the device is unlinked and starts over.
                Self.trace("link and sync: unlinking (\(e))")
                deleteAllData()
            } catch {
                Self.trace("link failed: \(error)")    // errors carry no message content
                if let e = error as? ChatRequestError, case .http(_, _, let body) = e {
                    Self.trace("link failed: server said \(String(decoding: body.prefix(300), as: UTF8.self))")
                }
                phase = Self.failure(error, scanned: { if case .linking(.loaded) = phase { true } else { phase == .linkInProgress } }())
            }
        }
    }

    struct InstallError: Error {}

    /// Mock-server runs only (`SIGNALSAFE_MOCK_REPLY=<text>`): open the first chat that has a
    /// message and send the text through the composer path, once.
    private var mockReplied = false
    private func mockAutoReply() {
        guard Self.mockReadyPath != nil, !mockReplied, let text = ProcessInfo.processInfo.environment["SIGNALSAFE_MOCK_REPLY"],
              phase == .ready, let first = conversations.first(where: { $0.lastMessage?.direction == .incoming }) else { return }
        mockReplied = true
        selectedConversationId = first.id
        Task {
            try? await Task.sleep(for: .seconds(2))
            if !first.isAccepted { respond(first.id, .accept) }
            try? await Task.sleep(for: .seconds(1))
            draft = text
            sendDraft()
            // SIGNALSAFE_MOCK_KEYCHANGE_REPLY=<text>: once the chat shows a safety-number
            // notice, send this through the composer (the review dialog comes up), and
            // confirm the dialog a few seconds later.
            if let second = ProcessInfo.processInfo.environment["SIGNALSAFE_MOCK_KEYCHANGE_REPLY"] {
                for _ in 0..<240 {
                    try? await Task.sleep(for: .milliseconds(250))
                    guard messages.contains(where: { if case .keyChange = $0.notice { true } else { false } }) else { continue }
                    draft = second
                    sendDraft()
                    try? await Task.sleep(for: .seconds(1))
                    Self.trace("identity review \(identityReview == nil ? "not shown" : "shown for \(identityReview?.contacts.count ?? 0) contact(s)")")
                    try? await Task.sleep(for: .seconds(6))
                    if let review = identityReview { confirmIdentityReview(review.id) }
                    break
                }
            }
            // SIGNALSAFE_MOCK_LIGHTBOX=1: open the newest downloaded video in the Lightbox; =photos:
            // the first of the newest message with two or more downloaded photos.
            let mockLightbox = ProcessInfo.processInfo.environment["SIGNALSAFE_MOCK_LIGHTBOX"]
            if mockLightbox == "photos" {
                for _ in 0..<40 {
                    try? await Task.sleep(for: .milliseconds(250))
                    if let m = messages.last(where: { $0.attachments.filter { AttachmentPolicy.isImage($0.attachment.contentType) && $0.attachment.isDownloaded }.count >= 2 }) {
                        openLightbox(m, index: 0)
                        return
                    }
                }
                return Self.trace("lightbox: no downloaded album")
            }
            guard mockLightbox == "1" else { return }
            for _ in 0..<40 {
                try? await Task.sleep(for: .milliseconds(250))
                if let m = messages.last(where: { $0.attachments.contains { AttachmentPolicy.isVideo($0.attachment.contentType) && $0.attachment.isDownloaded } }),
                   let i = m.attachments.map(\.attachment).filter({ AttachmentPolicy.isImage($0.contentType) || AttachmentPolicy.isVideo($0.contentType) })
                    .firstIndex(where: { AttachmentPolicy.isVideo($0.contentType) }) {
                    openLightbox(m, index: i)
                    return
                }
            }
            Self.trace("lightbox: no downloaded video")
        }
    }

    /// A line on stderr: mock-server runs (full detail, fake data), or `SIGNALSAFE_TRACE=1`
    /// (event kinds and counts only — never message text, names or numbers).
    nonisolated static let tracing = mockReadyPath != nil || ProcessInfo.processInfo.environment["SIGNALSAFE_TRACE"] == "1"
    nonisolated static func kind(_ e: ReceiveEvent) -> String { String(String(describing: e).prefix { $0 != "(" }) }
    nonisolated static func trace(_ s: some StringProtocol) {
        guard tracing else { return }
        FileHandle.standardError.write(Data((String(s) + "\n").utf8))
    }

    /// Upstream InstallScreen: 409 → TooManyDevices, 499 → TooOld; other failures once the
    /// QR code was shown → ConnectionFailed; before that the QR step's own error.
    static func failure(_ error: Error, scanned: Bool) -> Phase {
        if let e = error as? ChatRequestError, case .http(let status, _, _) = e {
            if status == 409 { return .linkError(.tooManyDevices) }
            if status == 499 { return .linkError(.tooOld) }
        }
        // The provisioning socket closing before a scan is the QR code expiring (retry).
        if case .provisioningClosed = error as? LinkError { return .linking(.loadFailed(.timeout)) }
        if scanned, error is LinkError || error is ChatRequestError { return .linkError(.connectionFailed) }
        return .linking(.loadFailed(qrError(error)))
    }

    static func qrError(_ error: Error) -> InstallScreenQRCodeError {
        let text = String(describing: error).lowercased()
        if text.contains("timeout") || text.contains("timed out") { return .timeout }
        if text.contains("connect") || text.contains("network") || text.contains("offline") { return .networkIssue }
        return .unknown
    }

    private func becameReady(_ session: SignalClient.Session, client: SignalClient) {
        self.session = session
        isUnlinked = false
        observeMediaAvailability()
        connectivity?.stop()
        connectivity = ConnectivityMonitor {
            Self.trace("connectivity: woke or network changed, reconnecting")
            Task { await client.reconnectNow() }
        }
        ourAci = session.account.aci
        phase = .ready
        // Startup storage-service sync (upstream runStorageServiceSyncJob): contacts, groups,
        // account settings, pinned chats.
        Task {
            do {
                if let r = try await session.storage.sync() {
                    Self.trace("storage sync: version \(r.version), \(r.contacts) contacts, \(r.groups) groups, account \(r.account), \(r.other) other, \(r.errors) errors")
                } else {
                    Self.trace("storage sync: up to date")
                }
            } catch {
                Self.trace("storage sync failed: \(error)")
            }
            await client.refreshIncomplete()
        }
        startCalling()
        startAnnouncements(session, database: client.database)
        traceSendHealth(session)
        identityStopsTask?.cancel()
        identityStopsTask = observeIdentityStops(session)
        eventsTask?.cancel()
        eventsTask = Task { [weak self] in
            for await e in await client.events() {
                if case .callMessage(let call) = e { self?.handleCallMessage(call) }
                // A group call started (peek it) and call history stored by the receiver.
                if case .groupCallUpdate = e { self?.forwardToCalling(e) }
                if case .callHistoryChanged = e { self?.forwardToCalling(e) }
                Self.trace(Self.mockReadyPath != nil ? "event \(e)".prefix(160) : "event \(Self.kind(e))")
                if case .message(_, let conversationId, let sender, _, _, _, _, _) = e { self?.clearTyping(conversationId, sender) }
                self.map { $0.onEvent?(e, $0) }
            }
        }
    }

    private func observeInbox(_ db: SignalDatabase) {
        inboxTask?.cancel()
        inboxTask = Task { [weak self] in
            do {
                for try await rows in db.inboxUpdates() {
                    Self.trace(Self.mockReadyPath != nil ? "inbox \(rows.map { "\($0.title): \($0.lastMessage?.body ?? "-") (\($0.unreadCount))" })"
                                                         : "inbox: \(rows.count) conversations, \(rows.reduce(0) { $0 + $1.unreadCount }) unread")
                    self?.conversations = rows
                    self?.mockAutoReply()
                }
            } catch {}
        }
        storiesTask?.cancel()
        storiesTask = Task { [weak self] in
            do { for try await rows in db.storyUpdates() { self?.stories = rows } } catch {}
        }
        notificationSettingsTask?.cancel()
        notificationSettingsTask = Task { [weak self] in
            do { for try await n in db.notificationSettingsUpdates() { self?.notificationSettings = n } } catch {}
        }
        blockedTask?.cancel()
        blockedTask = Task { [weak self] in
            do { for try await ids in db.blockedUpdates() { self?.blockedConversationIds = ids } } catch {}
        }
        foldersTask?.cancel()
        foldersTask = Task { [weak self] in
            do { for try await f in db.chatFolderUpdates() { self?.chatFolders = f } } catch {}
        }
        profilesTask?.cancel()
        profilesTask = Task { [weak self] in
            do { for try await p in db.notificationProfilesUpdates() { self?.notificationProfiles = p } } catch {}
        }
        storyListsTask?.cancel()
        storyListsTask = Task { [weak self] in
            do { for try await lists in db.storyListUpdates() { self?.storyLists = lists } } catch {}
        }
        settingsTask?.cancel()
        settingsTask = Task { [weak self] in
            do {
                for try await s in db.accountSettingsUpdates() { self?.accountSettings = s }
            } catch {}
        }
        contactsTask?.cancel()
        contactsTask = Task { [weak self] in
            do {
                for try await all in db.contactUpdates() { self?.contacts = all }
            } catch {}
        }
    }

    private func observeTimeline(leaving previous: String? = nil) {
        if let previous {
            saveDraft(previous)
            // The chat left keeps its attachments, and a recording in progress joins them
            // (ChatsTab's saveDraftRecordingIfNeeded); the chat opened gets its own back.
            stagedByConversation[previous] = staged.isEmpty ? nil : staged
            saveDraftRecordingIfNeeded(previous)
        }
        staged = selectedConversationId.flatMap { stagedByConversation.removeValue(forKey: $0) } ?? []
        composer.cancelPendingDraft()
        restoredDraftText = nil
        unreadMarker = nil
        timelineLimit = Self.timelinePage
        haveOldest = true
        isLoadingOlder = false
        if let c = selectedConversationId.flatMap(conversation) {
            Self.trace("open chat: \(c.kind), accepted \(c.isAccepted), serviceId \(c.serviceId != nil), masterKey \(c.masterKey != nil)")
        }
        timelineTask?.cancel()
        messages = []
        cancelRecording()    // (one still going was saved as a draft above)
        stopInlineVideo()
        resetLinkPreview()
        draft = ""
        quotedMessageId = nil
        editingMessageId = nil
        selectedMessageIds = nil
        messageDetailId = nil
        closeGifPlayers()
        draftSaveTask?.cancel()    // clearing the composer above is not an edit of the next chat's draft
        panels = []
        observePins()
        observeDetails()
        observeConversationColor()
        guard let id = selectedConversationId, let db = client?.database else { return }
        restoreDraft(id)
        restoreQuote(id)
        observeTimelineRows(id)
        // A message we are waiting to be resent keeps its later place once the chat has been read.
        if let messenger = session?.messenger { Task { try? await messenger.conversationOpened(id) } }
        // A group chat's call is looked at when it opens (Timeline's maybePeekGroupCall).
        peekGroupCall(id)
        // The divider is placed from what was unread before the chat is marked read; a page
        // large enough to hold it is loaded.
        Task { [weak self] in
            let unseen = try? await db.unseen(conversationId: id)
            guard let self, self.selectedConversationId == id else { return }
            self.unreadMarker = unseen
            if let unseen, unseen.count + 10 > self.timelineLimit {
                self.timelineLimit = unseen.count + 10
                self.observeTimelineRows(id)
            }
            // What is read is what scrolls into view (markVisibleRead); opening only clears a
            // "marked unread".
            self.clearMarkedUnread(id)
        }
    }

    /// (Re)starts the open chat's timeline at the current page size.
    private func observeTimelineRows(_ id: String) {
        guard let db = client?.database else { return }
        timelineTask?.cancel()
        unreadCountsTask?.cancel()
        newestVisibleReceivedAt = nil
        unreadCounts = .init(unread: 0, mentions: 0)
        unreadCountsTask = Task { [weak self] in
            do { for try await c in db.unreadCountUpdates(conversationId: id) { self?.unreadCounts = c } } catch {}
        }
        let limit = timelineLimit
        timelineTask = Task { [weak self] in
            do {
                for try await rows in db.timelineUpdates(conversationId: id, limit: limit) {
                    guard let self else { return }
                    self.messages = rows
                    // Calls, group and timer changes shown in the open chat are seen (upstream
                    // marks everything up to the newest message it shows), so they fold into
                    // their collapse sets once the chat is opened again.
                    let unseen = Set(rows.lazy.filter { $0.notice != nil && $0.isUnseen }.map(\.id))
                    if !unseen.isEmpty, DesktopActions.isActive, !unseen.isSubset(of: self.markedSeenNotices), let messenger = self.session?.messenger {
                        self.markedSeenNotices.formUnion(unseen)
                        Task { try? await messenger.markNoticesSeen(conversationId: id) }
                    }
                    self.haveOldest = rows.count < limit
                    self.isLoadingOlder = false
                    if let target = self.pendingScrollMessageId {
                        if rows.contains(where: { $0.id == target }) {
                            self.pendingScrollMessageId = nil
                            self.goToMessage(target)
                        } else if !self.haveOldest {
                            self.loadOlderMessages()    // the message to show is further back
                        }
                    }
                }
            } catch {}
        }
    }

    /// The timeline scrolled near its top: load the next older page.
    func loadOlderMessages() {
        guard !haveOldest, !isLoadingOlder, let id = selectedConversationId else { return }
        isLoadingOlder = true
        timelineLimit += Self.timelinePage
        observeTimelineRows(id)
    }

    // MARK: drafts

    /// Puts the chat's saved draft into its composer (once its text view exists).
    private func restoreDraft(_ id: String) {
        guard let c = conversation(id), let body = c.draft else { return }
        let ranges = draftRanges(c)
        restoredDraftText = ComposerController.displayText(body: body, ranges: ranges)
        composer.load(body: body, ranges: ranges, intoNewView: true)
    }

    /// The draft's saved quote, checked again (upstream showConversation → setQuoteByMessageId).
    private func restoreQuote(_ id: String) {
        guard conversation(id)?.quotedMessageId != nil, let messenger = session?.messenger else { return }
        Task { [weak self] in
            let quote = try? await messenger.draftQuote(id)
            guard let self, let quote, self.selectedConversationId == id, self.quotedMessageId == nil, self.editingMessageId == nil else { return }
            self.quotedMessageId = quote.messageId
            self.detachedQuote = quote
        }
    }

    /// `setQuoteByMessageId`: the composer quotes `messageId` (nil: none), kept with the draft.
    func setQuote(_ messageId: String?) {
        quotedMessageId = messageId
        guard let id = selectedConversationId, let messenger = session?.messenger else { return }
        let previous = quoteSaveTask
        quoteSaveTask = Task {
            await previous?.value
            do { try await messenger.saveQuote(id, messageId: messageId) } catch { Self.trace("quote not saved: \(error)") }
        }
    }

    /// A saved draft's ranges for the composer (mentions titled with the contact's name).
    func draftRanges(_ c: ConversationSummary) -> [BodyRange] {
        c.draftBodyRanges.map { r in
            switch r.kind {
            case .mention(let aci):
                BodyRange(start: r.start, length: r.length, kind: .mention(aci: aci, conversationID: aci, replacementText: contactTitle(aci)))
            case .style(let style):
                BodyRange(start: r.start, length: r.length, kind: .formatting(BodyRange.Style(rawValue: style) ?? .none))
            }
        }
    }

    /// Saves the draft a second after typing stops (so it survives quitting).
    func scheduleDraftSave() {
        guard editingMessageId == nil, let id = selectedConversationId else { return }
        draftSaveTask?.cancel()
        draftSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, self?.selectedConversationId == id else { return }
            self?.saveDraft(id)
        }
    }

    /// Stores the composer's text as `conversationId`'s draft (empty: clears it).
    func saveDraft(_ conversationId: String) {
        draftSaveTask?.cancel()
        guard let session, editingMessageId == nil else { return }
        let (body, ranges) = Self.trimmed(composer.outgoing(), fallback: draft)
        let coreRanges = Self.coreRanges(ranges)
        let saved = conversation(conversationId)
        if body.isEmpty && saved?.draft == nil { return }
        if body == saved?.draft && coreRanges == saved?.draftBodyRanges { return }
        Task { try? await session.messenger.saveDraft(conversationId, body: body, bodyRanges: coreRanges) }
    }

    /// The composer's ranges as SignalCore stores and sends them.
    static func coreRanges(_ ranges: [BodyRange]) -> [MessageBodyRange] {
        ranges.compactMap { r in
            switch r.kind {
            case .mention(let aci, _, _): MessageBodyRange(start: r.start, length: r.length, kind: .mention(aci: aci))
            case .formatting(let style, _) where style != .none: MessageBodyRange(start: r.start, length: r.length, kind: .style(style.rawValue))
            default: nil
            }
        }
    }

    /// Opening a chat marked unread clears the mark (upstream markConversationRead).
    func clearMarkedUnread(_ conversationId: String) {
        guard let session, conversations.first(where: { $0.id == conversationId })?.folderProps.markedUnread == true else { return }
        Task { try? await session.messenger.setMarkedUnread(conversationId, false) }
    }

    /// `markMessageRead`: the open chat is read up to the newest message on screen, while Serein
    /// is the active app (otherwise when it becomes active again).
    func markVisibleRead(upTo receivedAt: Int64) {
        guard let id = selectedConversationId else { return }
        newestVisibleReceivedAt = max(newestVisibleReceivedAt ?? 0, receivedAt)
        guard DesktopActions.isActive, unreadCounts.unread > 0, let session else { return }
        Task { _ = try? await session.messenger.markRead(conversationId: id, upTo: receivedAt) }
    }

    /// Serein became active: what was on screen meanwhile is read.
    func markVisibleReadOnActivation() {
        if let r = newestVisibleReceivedAt { markVisibleRead(upTo: r) }
    }

    /// `scrollToOldestUnreadMention`
    func scrollToOldestUnreadMention() {
        guard let id = selectedConversationId, let db = clientDatabase else { return }
        Task { [weak self] in
            if let target = try? await db.oldestUnreadMention(conversationId: id), self?.selectedConversationId == id { self?.goToMessage(target) }
        }
    }

    func markRead(_ conversationId: String, force: Bool = false) {
        guard let session else { return }
        let c = conversations.first(where: { $0.id == conversationId })
        // Opening a chat marked unread clears the mark (upstream markConversationRead).
        if c?.folderProps.markedUnread == true { Task { try? await session.messenger.setMarkedUnread(conversationId, false) } }
        // Unseen notices in the open chat count too (they become seen; nothing is sent for them).
        let unseenNotices = conversationId == selectedConversationId && messages.contains { $0.notice != nil && $0.isUnseen }
        guard force || c?.unreadCount ?? 0 > 0 || unseenNotices else { return }
        Task { _ = try? await session.messenger.markRead(conversationId: conversationId) }
    }

    /// A group member's or contact's title for message authors.
    func contactTitle(_ serviceId: String?) -> String { serviceId.flatMap { contacts[$0]?.title } ?? "Unknown contact" }

    /// `titleShortNoDefault`
    func contactShortTitle(_ serviceId: String?) -> String? { serviceId.flatMap { contacts[$0]?.titleShort } }

    func contactColor(_ serviceId: String?) -> String {
        serviceId.flatMap { contacts[$0]?.color } ?? ConversationQueries.avatarColor(serviceId: serviceId, e164: nil, groupId: nil)
    }

    var selectedConversation: ConversationSummary? { selectedConversationId.flatMap(conversation) }

    func conversation(_ id: String) -> ConversationSummary? {
        conversations.first { $0.id == id } ?? composable.first { $0.id == id } ?? (opened?.id == id ? opened : nil)
    }

    func startComposing() {
        guard let db = client?.database else { return }
        isComposing = true
        composeSearch = ""
        composeMode = .compose
        composeTask?.cancel()
        composeTask = Task { [weak self] in
            do {
                for try await rows in db.composableUpdates() { self?.composable = rows }
            } catch {}
        }
    }

    /// A one-off load of the composable list (the story send modal), when not composing.
    func loadComposable() {
        guard !isComposing, let db = client?.database else { return }
        Task { if let rows = try? await db.pool.read({ try ConversationQueries.composable($0) }) { composable = rows } }
    }

    func stopComposing() {
        isComposing = false
        composeSearch = ""
        composeMode = .compose
        groupAddition = GroupAddition()
        groupLookups = []
        newGroupName = ""
        newGroupTimer = 0
        newGroupAvatar = nil
        newGroupAvatarPreview = nil
        newGroupPhoto = nil
        isEditingNewGroupAvatar = false
        composeSelectedRegion = nil
        isChoosingCountry = false
        composeTask?.cancel()
    }

    /// A contact's 1:1 chat, by service id (a group member's "Message"), created if new.
    func openDirect(serviceId: String) {
        guard let session else { return }
        Task {
            guard let id = try? await session.messenger.directConversation(serviceId: serviceId) else { return Self.trace("open direct failed") }
            await openNew(id)
        }
    }

    /// Blocks a contact by service id (from a member's contact modal).
    func blockContact(_ serviceId: String) {
        guard let db = client?.database, let session else { return }
        Task {
            guard let c = (try? await db.pool.read({ try ConversationQueries.composable($0) }))?.first(where: { $0.serviceId == serviceId }) else { return }
            try? await session.messenger.setBlocked(c.id, true)
        }
    }

    /// A contact or group chosen in compose: open it (it joins the inbox with its first message).
    func openFromCompose(_ id: String) {
        opened = composable.first { $0.id == id }
        stopComposing()
        selectedConversationId = id
    }

    /// The decoded image for a downloaded image attachment, loading it (plaintext from the
    /// local store → the media service → validated RGBA) the first time it is asked for.
    func image(for a: SignalCore.MessageAttachment) -> RGBAImage? {
        guard let path = a.path, a.isDownloaded, AttachmentPolicy.isImage(a.contentType) else { return nil }
        if let hit = images[path] { return hit }
        return loadImage(key: path, path: path, maxDimension: Self.displayMaxDimension) { store in try store.plaintext(of: a) }
    }

    /// Types with an animated form (GIF, APNG, animated WebP); the media service sniffs the bytes.
    static func mayAnimate(_ contentType: String) -> Bool {
        ["image/gif", "image/png", "image/apng", "image/webp"].contains(contentType.lowercased())
    }

    /// An image the timeline shows on its own (a message's only attachment, a sticker), as
    /// Chromium's `<img>` shows it: with every frame when it animates. Grids, quotes and the
    /// media gallery show `image(for:)`, as upstream shows thumbnails there.
    func animatedImage(for a: SignalCore.MessageAttachment) -> RGBAImage? {
        guard let path = a.path, a.isDownloaded, AttachmentPolicy.isImage(a.contentType) else { return nil }
        guard Self.mayAnimate(a.contentType) else { return image(for: a) }
        let key = "anim:" + path
        if let hit = images[key] { return hit }
        return loadImage(key: key, path: path, maxDimension: Self.displayMaxDimension, animated: true) { store in try store.plaintext(of: a) }
    }

    /// Caches a decoded image; an animation counts against `animationCacheBytes`.
    func storeImage(_ image: RGBAImage, key: String) {
        images[key] = image
        animations.removeAll { $0.key == key }
        frozenAnimations.remove(key)
        guard image.animation != nil else { return }
        animations.append((key, image.byteCount))
        var total = animations.reduce(0) { $0 + $1.bytes }
        while total > Self.animationCacheBytes, animations.count > 1 {
            let old = animations.removeFirst()
            total -= old.bytes
            if let shown = images[old.key] { images[old.key] = shown.still }
            frozenAnimations.insert(old.key)
        }
    }

    /// Drops a cached image and its animation's bookkeeping.
    func forgetImage(_ key: String) {
        images.removeValue(forKey: key)
        animations.removeAll { $0.key == key }
        frozenAnimations.remove(key)
    }

    /// Frozen animations decode again the next time they are shown.
    func thawAnimations() {
        for key in frozenAnimations { images.removeValue(forKey: key) }
        frozenAnimations = []
    }

    /// Decodes a stored file's pixels once (plaintext from the local store → the media
    /// service → validated RGBA), caching them under `key`. When it finishes, the file must
    /// still be referenced by a live message: by `messageId`'s own reference when a viewer of
    /// that message asked for it (it may have expired or been deleted during the decode, while
    /// another message still references the same file).
    /// `animated`: every frame (`displayAnimation`), not just the first.
    func loadImage(key: String, path: String, messageId: String? = nil, maxDimension: Int, animated: Bool = false,
                   plaintext: @escaping @Sendable (AttachmentStore) throws -> Data?) -> RGBAImage? {
        guard let session, !loadingImages.contains(key) else { return nil }
        let generation = mediaObservationGeneration
        loadingImages.insert(key)
        let store = session.attachmentStore, media = media
        Task {
            defer { loadingImages.remove(key) }
            guard let bytes = try? await Task.detached(operation: { try plaintext(store) }).value ?? nil,
                  let shown = await Self.decodeForDisplay(bytes, media: media, maxDimension: maxDimension, animated: animated),
                  generation == mediaObservationGeneration, mediaIsAvailable(path: path, messageId: messageId) else { return }
            imagePaths[key] = path
            storeImage(shown, key: key)
        }
        return nil
    }

    /// The media service's decode as a timeline image (2 pixels per point).
    static func decodeForDisplay(_ bytes: Data, media: MediaXPCClient, maxDimension: Int, animated: Bool) async -> RGBAImage? {
        if animated {
            guard let a = try? await media.displayAnimation(bytes, maxDimension: maxDimension) else { return nil }
            return RGBAImage(width: a.width, height: a.height, frames: a.frames, delays: a.delays, plays: a.plays, scale: 2)
        }
        guard let shown = try? await media.displayImage(bytes, maxDimension: maxDimension) else { return nil }
        return RGBAImage(width: shown.width, height: shown.height, pixels: shown.rgba, scale: 2)
    }

    /// A file chosen for the next message (CompositionArea's draft attachments).
    struct StagedAttachment: Identifiable {
        let id = UUID()
        var data: Data
        var contentType: String
        var fileName: String
        var preview: RGBAImage?
        var width: Int?
        var height: Int?
        var audioWaveform: Data?
        var duration: Double?
        /// AttachmentPointer flags (a saved recording is a voice message).
        var flags: Int?
    }
    /// The staged attachments of the chats not open (upstream's per-conversation
    /// `draftAttachments`, kept while Serein runs).
    @ObservationIgnored var stagedByConversation: [String: [StagedAttachment]] = [:]
    /// The staged image open in the media editor.
    var attachmentEditor: AttachmentEditing?
    /// A picked GIF waiting to be sent (GifDrafts.swift), and the one waiting for "replace the
    /// attachments?".
    var draftGif: DraftGif?
    var confirmGifSelection: FunGifItem?
    @ObservationIgnored var draftGifTask: Task<Void, Never>?
    private(set) var staged: [StagedAttachment] = [] {
        // "If we have attachments, don't add link preview".
        didSet {
            if staged.isEmpty != oldValue.isEmpty { maybeGrabLinkPreview() }
            if staged.isEmpty { composerHighQuality = nil }   // REPLACE_ATTACHMENTS with none
        }
    }
    /// The composer's HD button for this draft (`shouldSendHighQualityAttachments`); nil
    /// follows Settings → Data usage → Sent media quality.
    var composerHighQuality: Bool?
    var sendsHighQuality: Bool { composerHighQuality ?? (accountSettings.sentMediaQuality == .high) }
    /// Upstream's outgoing limit (getMaximumOutgoingAttachmentSize default, 100 MiB).
    nonisolated static let maxAttachmentBytes = 100 * 1024 * 1024

    /// The 📎 menu: an open panel for photos and videos, or any file.
    func pickAttachments(mediaOnly: Bool) {
        let urls = DesktopActions.chooseFiles(types: mediaOnly ? [.image, .movie] : [], multiple: true)
        for url in urls { stage(url) }
    }

    /// Reads a chosen file; images get a preview decoded by the media service (never here).
    @discardableResult
    func stage(_ url: URL) -> Bool {
        guard let file = Self.readDropped(url) else {
            Self.trace("attach: file unreadable or too large")
            return false
        }
        stage(file.data, contentType: file.contentType, fileName: file.fileName)
        return true
    }

    /// Attach one representation of each copied image. Finder files keep their names, and a
    /// browser's unavailable file URL can fall back to its promise or its inline image bytes.
    /// A Finder file that cannot be attached (a folder, one too large) never does: its item's
    /// image is the file's icon.
    #if os(macOS)
    func pasteAttachments(_ pasteboard: NSPasteboard) -> Bool {
        guard selectedConversationId != nil, editingMessageId == nil else { return false }
        // The fallback class keeps one object per pasteboard item, so a Finder URL and an
        // inline image can be pasted together, in order. AppKit opens file URLs with scope.
        let objects = pasteboard.readObjects(forClasses: [NSURL.self, NSPasteboardItem.self],
                                             options: [.urlReadingFileURLsOnly: true]) ?? []
        let urls = objects.map { $0 as? URL }
        let files = urls.map { $0.flatMap(Self.readDropped) }
        if !files.contains(where: { $0 != nil }), receivePromisedFiles(pasteboard) { return true }

        var handled = false
        for (index, item) in (pasteboard.pasteboardItems ?? []).enumerated() {
            if files.indices.contains(index), let file = files[index] {
                stage(file.data, contentType: file.contentType, fileName: file.fileName)
                handled = true
                continue
            }
            if urls.indices.contains(index), let url = urls[index], Self.fileExists(url) {
                Self.trace("paste: file unreadable or too large")
                toast = .unableToLoadAttachment
                handled = true
                continue
            }
            let types = ComposerAttachmentPasteboard.imageTypes.filter { item.types.contains(NSPasteboard.PasteboardType($0.identifier)) }
            guard !types.isEmpty else { continue }
            handled = true
            guard let image = Self.pastedImage(item, types: types) else {
                toast = .unableToLoadAttachment
                continue
            }
            stage(image.data, contentType: image.contentType, fileName: image.fileName)
        }
        return handled
    }

    /// Whether something is at a pasted file URL (a security-scoped one opened for the check).
    nonisolated static func fileExists(_ url: URL) -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return FileManager.default.fileExists(atPath: url.path)
    }

    private static func pastedImage(_ item: NSPasteboardItem, types: [UTType]) -> DroppedFile? {
        for type in types {
            guard let data = item.data(forType: NSPasteboard.PasteboardType(type.identifier)), !data.isEmpty,
                  data.count <= maxAttachmentBytes, let mime = type.preferredMIMEType,
                  let ext = type.preferredFilenameExtension else { continue }
            // Clipboard TIFF becomes a PNG when it is staged (`stage`), with no file name.
            let name = type == .tiff ? "" : "image.\(type == .jpeg ? "jpg" : ext)"
            return DroppedFile(data: data, contentType: mime, fileName: name)
        }
        return nil
    }

    #endif

    func stage(_ data: Data, contentType type: String, fileName: String) {
        guard selectedConversationId != nil, editingMessageId == nil else { return }
        // preProcessAttachment: no dangerous files, and only what receivers will show of a
        // message (up to 32 photos and videos, or one other file).
        if Self.isFileDangerous(fileName) { toast = .dangerousFileType; return }
        switch AttachmentPolicy.draftRefusal(adding: type, fileName: fileName, to: staged.map { ($0.contentType, $0.fileName) }) {
        case .maxAttachments?: toast = .maxAttachments; return
        case .unsupportedMultiAttachment?: toast = .unsupportedMultiAttachment; return
        case .cannotMixMultiAndNonMultiAttachments?: toast = .cannotMixMultiAndNonMultiAttachments; return
        case nil: break
        }
        let item = StagedAttachment(data: data, contentType: type, fileName: fileName)
        staged.append(item)
        let heic = AttachmentServices.isHeic(type, fileName: fileName)
        // A pasted TIFF bitmap (AppKit's, no file name) becomes the PNG Chromium hands upstream
        // for a pasted image. TIFF is never displayed: a TIFF file stays a file.
        let pastedTIFF = type == "image/tiff" && fileName.isEmpty
        guard AttachmentPolicy.isImage(type) || heic else { return }
        let media = media
        Task {
            var shownData = data
            // handleImageAttachment: a HEIC photo's draft is the JPEG it converts to (quality
            // 0.75, no file name). If it cannot be converted it stays the file it is.
            if heic {
                guard let converted = try? await media.convertHEIC(data) else { return }
                guard let i = staged.firstIndex(where: { $0.id == item.id }) else { return }
                staged[i].data = converted.data
                staged[i].contentType = "image/jpeg"
                staged[i].fileName = ""
                shownData = converted.data
            }
            if pastedTIFF {
                // A bitmap the media service cannot read is not attached.
                guard let converted = try? await media.convertTIFF(data) else {
                    if let i = staged.firstIndex(where: { $0.id == item.id }) {
                        staged.remove(at: i)
                        toast = .unableToLoadAttachment
                    }
                    return
                }
                guard let i = staged.firstIndex(where: { $0.id == item.id }) else { return }
                staged[i].data = converted.data
                staged[i].contentType = "image/png"
                shownData = converted.data
            }
            guard let shown = try? await media.displayImage(shownData, maxDimension: 512) else { return }
            if let i = staged.firstIndex(where: { $0.id == item.id }) {
                staged[i].preview = RGBAImage(width: shown.width, height: shown.height, pixels: shown.rgba, scale: 2)
                staged[i].width = shown.originalWidth
                staged[i].height = shown.originalHeight
            }
        }
    }

    func removeStaged(at index: Int) { if staged.indices.contains(index) { staged.remove(at: index) } }
    func clearStaged() { staged.removeAll() }

    /// `isImageTypeSupported` (GoogleChrome.std.ts): what the media editor opens.
    static let editableImageTypes: Set<String> = ["image/avif", "image/bmp", "image/gif", "image/jpeg", "image/webp", "image/x-xbitmap",
                                                  "image/vnd.microsoft.icon", "image/ico", "image/icon", "image/x-icon", "image/apng", "image/png"]

    /// CompositionArea's `maybeEditAttachment`: a staged image opens in the media editor.
    func editStaged(at index: Int) {
        guard staged.indices.contains(index), Self.editableImageTypes.contains(staged[index].contentType) else { return }
        let item = staged[index], media = media
        Task {
            guard let shown = try? await media.displayImage(item.data, maxDimension: Self.mediaEditorMaxDimension) else {
                toast = .unableToLoadAttachment
                return
            }
            guard staged.contains(where: { $0.id == item.id }) else { return }
            attachmentEditor = AttachmentEditing(id: item.id, image: RGBAImage(width: shown.width, height: shown.height, pixels: shown.rgba, scale: 1))
        }
    }

    /// The editor's image at most this big on its longer side.
    static let mediaEditorMaxDimension = 4096

    /// The editor's Done: the edited image replaces the staged one; view-once, HD and the
    /// composer's text follow the editor (the caption becomes the message's text).
    func finishEditingStaged(_ r: MediaEditorResult) {
        guard let e = attachmentEditor else { return }
        attachmentEditor = nil
        guard let i = staged.firstIndex(where: { $0.id == e.id }) else { return }
        staged[i].data = r.data
        staged[i].contentType = r.contentType
        staged[i].width = r.width
        staged[i].height = r.height
        if Self.isViewOnceEligible(staged.map(\.contentType), quoting: quotedMessageId) { draftViewOnce = r.isViewOnce }
        if r.isHighQuality != sendsHighQuality { composerHighQuality = r.isHighQuality }
        composer.load(body: r.caption ?? "", ranges: [])
        let id = e.id, media = media, data = r.data
        Task {
            guard let shown = try? await media.displayImage(data, maxDimension: 512),
                  let j = staged.firstIndex(where: { $0.id == id }) else { return }
            staged[j].preview = RGBAImage(width: shown.width, height: shown.height, pixels: shown.rgba, scale: 2)
        }
    }

    /// A finished recording as a draft voice message of `conversationId` (its composer's if it
    /// is open, else kept for when it is).
    func stageRecording(_ note: VoiceNote, conversationId: String) {
        let item = StagedAttachment(data: note.data, contentType: "audio/mpeg", fileName: "",
                                    audioWaveform: Data(note.waveform.map(UInt8.init(clamping:))), duration: note.duration, flags: Self.voiceMessageFlag)
        if selectedConversationId == conversationId {
            staged.append(item)
        } else {
            stagedByConversation[conversationId, default: []].append(item)
        }
    }

    /// A received message's notification (upstream maybeNotify): nil when the policy says
    /// none (muted, profile, read already, our own, a story we do not show…).
    func notification(for messageId: String, i18n: Localizer) async -> (PendingNotification, NotificationAuthorization)? {
        guard let db = client?.database, let aci = ourAci, let owner = session?.messenger else { return nil }
        let found = try? await db.pool.read { db -> (NotificationAuthorization, GroupV2State?)? in
            guard let auth = try NotificationAuthorization.load(db, messageId: messageId, aci: aci) else { return nil }
            let group = auth.pending.groupChange == nil ? nil : try GroupStore.load(db, conversationId: auth.pending.conversationId)?.state
            return (auth, group)
        }
        guard let (auth, group) = found, session?.messenger === owner else { return nil }
        var pending = auth.pending
        if let json = pending.groupChange, let change = try? JSONDecoder().decode(GroupV2ChangeModel.self, from: json) {
            let renderer = GroupChangeRenderer(i18n: i18n, ourAci: aci, ourPni: nil, areWeAdmin: group?.isAdmin(aci) ?? false,
                                               renderContact: { CSSTextRun(bidiIsolate(self.contactTitle($0))) })
            pending.body = renderer.render(change).map { $0.text.map(\.text).joined() }.joined(separator: " ")
        }
        return (pending, auth)
    }

    /// The Dock badge (upstream getUnreadCountForBadge), live.
    func badgeUpdates() -> AsyncThrowingStream<Int, Error>? {
        client?.database.observe { try NotificationPolicy.badgeCount($0) }
    }

    /// The selected folder's chats (All chats, or no folder: every chat).
    var folderFilteredConversations: [ConversationSummary] {
        guard let id = selectedChatFolderId, let folder = chatFolders.first(where: { $0.id == id }), folder.folderType == .custom else {
            return conversations
        }
        return conversations.filter { ChatFolderStore.contains(folder, $0.folderProps) }
    }

    /// Settings → Notifications → Reset (`onResetNotificationSettings`): the account's settings
    /// back to their defaults, and every chat's own choices cleared.
    func resetNotificationSettings() {
        saveNotificationSettings { $0 = SignalCore.NotificationSettings() }
        guard let session else { return }
        Task {
            do { try await session.messenger.resetAllNotificationSettings() } catch { Self.trace("notification reset failed: \(error)") }
        }
    }

    /// The profile editor's name and about (`onProfileChanged`): written to the server, then here.
    func writeOwnProfile(_ fields: OwnProfileFields) {
        guard let writer = session?.profileWriter else { return }
        Task {
            do { try await writer.write(fields: fields) } catch {
                Self.trace("profile not changed: \(error)")
                toast = .error
            }
        }
    }

    func setShowUnreadReminders(_ conversationId: String, _ on: Bool) {
        guard let session else { return }
        Task {
            do { try await session.messenger.setShowUnreadReminders(conversationId, on) } catch { Self.trace("unread reminders not changed: \(error)") }
        }
    }

    /// Settings → Chats → "Sync now" (`makeSyncRequest`): contacts, blocked list, configuration
    /// and keys asked of the primary again.
    func requestSyncNow() async throws {
        guard let session else { throw InstallError() }
        try await session.messenger.requestSync()
    }

    func saveNotificationSettings(_ change: (inout SignalCore.NotificationSettings) -> Void) {
        var n = notificationSettings
        change(&n)
        guard n != notificationSettings, let session else { return }
        notificationSettings = n
        let saved = n
        // Saved, and "notify … while muted" synced to our other devices (AccountRecord).
        Task {
            do { try await session.messenger.saveNotificationSettings(saved) } catch { Self.trace("notification settings failed: \(error)") }
        }
    }

    /// Chat folder changes (stored, and written back to the storage service).
    func editChatFolders(_ change: @escaping @Sendable (Database) throws -> Void) {
        guard let db = client?.database else { return }
        Task {
            do { try await db.pool.write { try change($0) } } catch { Self.trace("chat folder change failed: \(error)") }
        }
    }

    /// Unblock (upstream: the message-request ACCEPT response, synced to our devices).
    func unblock(_ conversationId: String) { respond(conversationId, .accept) }

    func accountEntropyPool() async -> String? { try? await client?.database.accountEntropyPool() }

    /// `updateChatFolderMute`: every chat in the folder muted for that long, or unmuted.
    func muteFolder(_ id: String, _ option: MuteOption?) {
        guard let folder = chatFolders.first(where: { $0.id == id }) else { return }
        for c in conversations where ChatFolderStore.contains(folder, c.folderProps, ignoreShowOnlyUnread: true, ignoreShowMutedChats: true) {
            setMute(option, for: c.id)
        }
    }

    /// Upstream `markChatFolderRead`: every unread chat in the folder.
    func markFolderRead(_ id: String) {
        guard let folder = chatFolders.first(where: { $0.id == id }) else { return }
        for c in conversations where c.unreadCount > 0 && ChatFolderStore.contains(folder, c.folderProps, ignoreShowOnlyUnread: true) {
            markRead(c.id, force: true)
        }
    }

    /// The sticker creator's upload: encrypt the pack, upload it, and return its share link.
    func stickerUpload() -> ((String, String, [(Data, String?)], Data, @escaping @MainActor () -> Void) async throws -> URL)? {
        guard let session, let client else { return nil }
        let cdn = client.config.endpoints.cdnURLs[0]
        return { title, author, stickers, cover, progress in
            guard let cdn else { throw InstallError() }
            let draft = StickerPackDraft(title: title, author: author, stickers: stickers.map { .init(data: $0.0, emoji: $0.1) }, cover: cover)
            let pack = try StickerPackUpload.encrypt(draft)
            let id = try await StickerPackUpload.upload(pack, socket: client.socket, http: session.http, cdn: cdn) {
                Task { @MainActor in progress() }
            }
            return StickerPackUpload.shareURL(packId: id, packKey: pack.packKey)
        }
    }

    // MARK: plaintext export (Settings → Chats → Export chat history)

    var exportStep: PlaintextExportStep?
    private var exportTask: Task<Void, Never>?

    func startPlaintextExport() { exportStep = .confirmingExport }

    func cancelPlaintextExport() {
        exportTask?.cancel()
        exportStep = nil
    }

    /// After the OS check: pick a folder, export into a new folder there, with progress.
    func runPlaintextExport(includeMedia: Bool) {
        guard let session, let db = client?.database else { return }
        exportStep = .choosingLocation(includeMedia: includeMedia)
        guard let target = DesktopActions.chooseFiles(folders: true, prompt: "Export").first else { exportStep = nil; return }
        exportStep = .exportingMessages(exportPath: target.path)
        let account = session.account, store = session.attachmentStore
        exportTask = Task {
            do {
                let result = try await PlaintextExport.export(database: db, account: account, attachments: includeMedia ? store : nil, to: target,
                                                              includeMedia: includeMedia) { current, total in
                    // Media progress once there are bytes to copy (messages first, without a bar).
                    guard total > 0 else { return }
                    Task { @MainActor in
                        guard self.exportStep != nil else { return }
                        self.exportStep = .exportingAttachments(exportPath: target.path, totalBytes: Int(total), currentBytes: Int(current))
                    }
                }
                exportStep = .complete(exportPath: result.exportDirectory.path)
            } catch PlaintextExportError.notEnoughStorage(let needed) {
                exportStep = .error(.notEnoughStorage(bytesNeeded: Int(needed)))
            } catch is CancellationError {
                exportStep = nil
            } catch let e as CocoaError where e.code == .fileWriteNoPermission {
                exportStep = .error(.storagePermissions)
            } catch {
                Self.trace("export failed: \(error)")
                exportStep = .error(.general)
            }
        }
    }

    // MARK: stories

    func markStoryViewed(_ id: String) {
        guard let session, stories.first(where: { $0.id == id })?.isUnread == true else { return }
        Task { try? await session.messenger.markStoryViewed(storyId: id) }
    }

    /// Sends a story to distribution lists and group conversations (their master keys).
    func sendStory(_ content: OutgoingStoryContent, listIds: [String], groupConversationIds: [String]) {
        guard let session else { return }
        let keys = groupConversationIds.compactMap { conversation($0)?.masterKey }
        Task {
            do {
                _ = try await session.messenger.sendStory(content, listIds: listIds, groupMasterKeys: keys)
                Self.trace("story: queued to \(listIds.count) lists, \(keys.count) groups")
            } catch {
                Self.trace("story failed: \(error)")
            }
        }
    }

    /// `sendStoryMessage`'s `blockSendUntilConversationsAreVerified`: recipients whose safety
    /// number changed are put to the user first; cancelling sends nothing.
    func sendStoryAfterReview(_ content: OutgoingStoryContent, listIds: [String], groupConversationIds: [String], recipients: [String]) {
        guard let session else { return }
        Task {
            let pending: [String]
            do { pending = try await session.messenger.identitiesNeedingApproval(serviceIds: recipients) } catch {
                Self.trace("story identity check failed: \(error)")
                pending = []     // the identity store still refuses unapproved keys
            }
            let send: @MainActor () -> Void = { self.sendStory(content, listIds: listIds, groupConversationIds: groupConversationIds) }
            if pending.isEmpty { send() } else { await review(pending, confirmed: send) }
        }
    }

    func replyToStory(_ id: String, body: String = "", emoji: String? = nil) {
        guard let session else { return }
        Task {
            do { _ = try await session.messenger.sendStoryReply(storyId: id, body: body, emoji: emoji) }
            catch { Self.trace("story reply failed: \(error)") }
        }
    }

    /// An image or video for a media story, chosen in an open panel (preview via the service).
    func pickStoryMedia() async -> StagedAttachment? {
        guard let url = DesktopActions.chooseFiles(types: [.image, .movie]).first,
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= Self.maxAttachmentBytes,
              let data = try? Data(contentsOf: url) else { return nil }
        let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        var item = StagedAttachment(data: data, contentType: type, fileName: url.lastPathComponent)
        if AttachmentPolicy.isImage(type), let shown = try? await media.displayImage(data, maxDimension: 1024) {
            item.preview = RGBAImage(width: shown.width, height: shown.height, pixels: shown.rgba, scale: 2)
            item.width = shown.originalWidth
            item.height = shown.originalHeight
        }
        return item
    }

    /// A notification was clicked: open its chat.
    func open(conversationId: String) {
        stopComposing()
        selectedConversationId = conversationId
    }

    /// A contact's or group's avatar, decoded by the media service the first time it is shown.
    @ObservationIgnored let avatars = ObservedCache<RGBAImage>()
    @ObservationIgnored private var loadingAvatars: Set<String> = []
    func avatarImage(_ file: LocalFile?) -> RGBAImage? {
        guard let file else { return nil }
        if let hit = avatars[file.path] { return hit }
        guard let session, !loadingAvatars.contains(file.path) else { return nil }
        loadingAvatars.insert(file.path)
        let store = session.attachmentStore, media = media
        Task {
            defer { loadingAvatars.remove(file.path) }
            guard let plaintext = try? await Task.detached(operation: { try store.plaintext(of: file) }).value,
                  let shown = try? await media.displayImage(plaintext, maxDimension: 256) else { return }
            avatars[file.path] = RGBAImage(width: shown.width, height: shown.height, pixels: shown.rgba, scale: 2)
        }
        return nil
    }

    /// MessageRequestActions: accept / block / delete / report (synced to our other devices);
    /// accepting downloads the media that waited for it.
    func respond(_ conversationId: String, _ response: MessageRequestResponse) {
        guard let session else { return }
        Task {
            try? await session.messenger.respondToMessageRequest(conversationId: conversationId, response, groups: session.groups)
            await session.downloads.tick()
            if response != .accept, selectedConversationId == conversationId { selectedConversationId = nil }
        }
    }

    /// Changes account settings (saved to the database and the storage service); only actual
    /// changes are written.
    func updateAccountSettings(_ change: (inout AccountSettings) -> Void) {
        var s = accountSettings
        change(&s)
        guard s != accountSettings, let db = client?.database else { return }
        accountSettings = s
        Task { try? await db.saveAccountSettings(s) }
    }

    /// Settings → Privacy → Phone number → Who can see my number. The setting changes once
    /// the server has the profile carrying it (ProfileWriter); a failure leaves it as it was.
    func setSharesPhoneNumber(_ everybody: Bool) {
        guard everybody != accountSettings.sharesPhoneNumber, let writer = session?.profileWriter else { return }
        Task {
            do { try await writer.setSharesNumber(everybody) } catch {
                Self.trace("phone number sharing not changed: \(error)")
                toast = .error
            }
        }
    }

    /// … → Who can find me by number.
    func setDiscoverableByPhoneNumber(_ on: Bool) {
        guard on != accountSettings.discoverableByPhoneNumber, let writer = session?.profileWriter else { return }
        Task {
            do { try await writer.setDiscoverable(on) } catch {
                Self.trace("phone number discoverability not changed: \(error)")
                toast = .error
            }
        }
    }

    /// The body without leading and trailing whitespace, its ranges moved (and clipped) to match.
    /// Falls back to the plain draft when the composer has no text view (tests, previews).
    static func trimmed(_ out: (body: String, ranges: [BodyRange]), fallback: String) -> (String, [BodyRange]) {
        let raw = out.body.isEmpty && !fallback.isEmpty ? fallback : out.body
        let units = Array(raw.utf16)
        func isSpace(_ u: UInt16) -> Bool { Unicode.Scalar(u).map { CharacterSet.whitespacesAndNewlines.contains($0) } ?? false }
        var lo = 0, hi = units.count
        while lo < hi, isSpace(units[lo]) { lo += 1 }
        while hi > lo, isSpace(units[hi - 1]) { hi -= 1 }
        let body = String(decoding: units[lo..<hi], as: UTF16.self)
        let ranges = (out.body.isEmpty ? [] : out.ranges).compactMap { r -> BodyRange? in
            let s = max(r.start, lo), e = min(r.start + r.length, hi)
            guard e > s else { return nil }
            var moved = r
            moved.start = s - lo
            moved.length = e - s
            return moved
        }
        return (body, ranges)
    }

    /// Sends the composer's text to the open conversation.
    func sendDraft() {
        // The composer's body (mentions as U+FFFC) and its ranges, trimmed like the text.
        let (body, bodyRanges) = Self.trimmed(composer.outgoing(), fallback: draft)
        Self.trace("send: draft \(body.count) chars, \(staged.count) attachments, session \(session != nil), conversation \(selectedConversation.map { "\($0.kind)" } ?? "none")")
        if let editing = editingMessageId {
            // An edit: the new text replaces the message's body (here and for everyone).
            guard !body.isEmpty, let session else { return }
            editingMessageId = nil
            draft = ""
            Task {
                do { try await session.messenger.edit(editing, newBody: body) } catch { Self.trace("edit failed: \(error)") }
            }
            return
        }
        guard !body.isEmpty || !staged.isEmpty, let session, let c = selectedConversation else { return }
        let attachments = staged.map { OutgoingAttachment(data: $0.data, contentType: $0.contentType, fileName: $0.fileName.isEmpty ? nil : $0.fileName,
                                                          flags: $0.flags, audioWaveform: $0.audioWaveform, duration: $0.duration) }
        // `canSendInHighQuality` (an image among the drafts) and the HD choice.
        let highQuality = sendsHighQuality && staged.contains { AttachmentPolicy.isImage($0.contentType) }
        let coreRanges = Self.coreRanges(bodyRanges)
        // `isViewOnce`: a lone photo or video, not a reply (SignalCore refuses anything else).
        let viewOnce = draftViewOnce && Self.isViewOnceEligible(staged.map(\.contentType), quoting: quotedMessageId)
        let preview = attachments.isEmpty && !viewOnce ? linkPreviewForSend(body) : nil
        resetLinkPreview()
        unreadMarker = nil    // upstream: sending clears the divider
        // What the draft was, for a cancelled safety-number review (taken before it is cleared).
        let stagedBefore = staged
        draft = ""
        staged = []
        draftViewOnce = false
        let quoting = quotedMessageId
        let previousDetachedQuote = detachedQuote
        quotedMessageId = nil
        // The send clears the saved quote, so a save still on its way goes first.
        let pendingQuoteSave = quoteSaveTask
        // Upstream blockSendUntilConversationsAreVerified: a changed safety number is put to
        // the user before anything is queued; cancelling leaves the draft as it was.
        afterIdentityReview(conversationId: c.id, send: { Task {
            await pendingQuoteSave?.value
            do {
                if c.kind == .group {
                    guard let key = c.masterKey else { return Self.trace("send failed: group has no master key") }
                    do {
                        _ = try await session.messenger.sendGroupMessage(body, attachments: attachments, preview: preview, quoting: quoting, bodyRanges: coreRanges, masterKey: key,
                                                                         highQuality: highQuality, viewOnce: viewOnce)
                    } catch GroupsServiceError.notAMember {
                        // No group state yet (the post-link group fetch is still running) or a stale
                        // one: bring the group up to date now, then send once more.
                        Self.trace("send: group state missing, fetching it")
                        _ = try await session.groups.update(try GroupKeys(masterKey: key))
                        _ = try await session.messenger.sendGroupMessage(body, attachments: attachments, preview: preview, quoting: quoting, bodyRanges: coreRanges, masterKey: key,
                                                                         highQuality: highQuality, viewOnce: viewOnce)
                    }
                } else {
                    guard let to = c.serviceId else { return Self.trace("send failed: contact has no service id") }
                    _ = try await session.messenger.sendMessage(body, attachments: attachments, preview: preview, quoting: quoting, bodyRanges: coreRanges, to: to,
                                                                    highQuality: highQuality, viewOnce: viewOnce)
                }
                Self.trace("send: queued")
            } catch {
                Self.trace("send failed: \(error)")
            }
        } }, cancelled: { [weak self] in
            guard let self, self.selectedConversationId == c.id, self.draft.isEmpty, self.staged.isEmpty else { return }
            self.draft = ComposerController.displayText(body: body, ranges: bodyRanges)
            self.composer.load(body: body, ranges: bodyRanges)
            self.staged = stagedBefore
            self.quotedMessageId = quoting
            self.detachedQuote = previousDetachedQuote
            self.draftViewOnce = viewOnce
        })
    }

    /// `isViewOnceEligible`: exactly one image or video, and not a reply.
    static func isViewOnceEligible(_ contentTypes: [String], quoting: String?) -> Bool {
        contentTypes.count == 1 && (AttachmentPolicy.isImage(contentTypes[0]) || AttachmentPolicy.isVideo(contentTypes[0])) && quoting == nil
    }
}

/// `ConfirmLeaveCallModal`'s data: a chat's call or a call link's.
enum PendingCallStart: Equatable {
    case conversation(String, video: Bool)
    case callLink(String)

    var conversationId: String {
        switch self {
        case .conversation(let id, _): id
        case .callLink(let roomId): roomId
        }
    }
}

/// A staged image in the media editor (its decoded pixels).
struct AttachmentEditing {
    let id: UUID
    let image: RGBAImage
}
