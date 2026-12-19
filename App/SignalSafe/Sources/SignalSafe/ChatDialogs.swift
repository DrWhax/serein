// The dialogs of a chat's settings, shown over the window: custom disappearing time, mute
// until, add group members, edit the group, a custom chat colour, forward messages.

import Foundation
import SignalCore
import SignalI18n
import SignalUI
import SwiftUI

struct ChatDialogs: View {
    @Bindable var session: SignalSession
    let i18n: Localizer

    /// ContactSpoofingReviewDialog for the open chat's warning: accept, block, delete or report
    /// the look-alike, or (a group admin) remove a member.
    @ViewBuilder func nameCollisionReview(_ people: [ContactSpoofingCandidate], _ check: ContactSpoofingCheck, conversationId: String) -> some View {
        let byId = Dictionary(people.map { ($0.conversationId, $0) }, uniquingKeysWith: { a, _ in a })
        let candidate = { (id: String) -> ContactSpoofingReviewDialog.Candidate? in
            guard let p = byId[id] else { return nil }
            var c = ContactSpoofingReviewDialog.Candidate(
                id: id, conversation: ContactSpoofingPerson(title: p.title, profileName: p.profileName, phoneNumber: p.e164, color: p.color,
                                                            avatar: session.avatarImage(p.avatar)),
                isSignalConnection: p.isSignalConnection, sharedGroupNames: p.sharedGroupNames)
            c.isBlocked = p.isBlocked
            c.canDeleteGroupData = p.serviceId.flatMap { session.contacts[$0]?.canDeleteGroupData } ?? false
            return c
        }
        let kind: ContactSpoofingReviewDialog.Kind? = switch check {
        case .directConversationWithSameTitle(let safe):
            candidate(conversationId).flatMap { lookalike in candidate(safe).map { .directConversationWithSameTitle(possiblyUnsafe: lookalike, safe: $0) } }
        case .multipleGroupMembersWithSameTitle(let collisions, _):
            .multipleGroupMembersWithSameTitle(
                areWeAdmin: session.details?.group?.isAdmin(session.ourAci ?? "") ?? false,
                hasGroupLink: session.details?.group.map { [GroupAccess.any, GroupAccess.administrator].contains($0.accessControl.addFromInviteLink) } ?? false,
                collisions: collisions.keys.sorted().map { title in (title: title, members: (collisions[title] ?? []).compactMap(candidate)) })
        }
        let close = { session.nameCollisionReview = nil }
        let respond = { (id: String, response: MessageRequestResponse) in
            close()
            session.respond(id, response)
        }
        if let kind {
            ContactSpoofingReviewDialog(
                kind: kind, acceptConversation: { respond($0, .accept) }, reportSpam: { respond($0, .spam) },
                blockAndReportSpam: { respond($0, .blockAndSpam) }, blockConversation: { respond($0, .block) },
                deleteConversation: { respond($0, .delete) },
                removeMember: { id, deleteData in
                    close()
                    if let aci = byId[id]?.serviceId { session.removeMember(aci, deleteData: deleteData) }
                },
                groupTitle: session.selectedConversation?.title ?? "", isGroupSuperRemoveEnabled: session.groupSuperRemoveEnabled,
                showContactModal: { id in
                    close()
                    session.contactModalId = id
                },
                onClose: close)
        }
    }

    var body: some View {
        if let review = session.identityReview { IdentityReviewDialog(session: session, review: review) }
        if let people = session.nameCollisionReview, let check = session.details?.contactSpoofing, let id = session.selectedConversationId {
            AxoBaseDialog.Host { nameCollisionReview(people, check, conversationId: id) }
        }
        if let sheet = session.safetyNumberSheet { SafetyNumberSheetDialog(session: session, sheet: sheet, i18n: i18n) }
        if let id = session.customTimerFor {
            AxoBaseDialog.Host {
                DisappearingTimeDialog(initialValue: max(60, session.details?.expireTimer ?? 60), onSubmit: { seconds in
                    session.customTimerFor = nil
                    if id == session.selectedConversationId { session.setDisappearingTimer(seconds) }
                }, onClose: { session.customTimerFor = nil })
            }
        }
        if let id = session.customMuteFor {
            AxoBaseDialog.Host {
                MuteUntilDialog(onSubmit: { date in
                    session.customMuteFor = nil
                    session.mute(id, until: date)
                }, onClose: { session.customMuteFor = nil })
            }
        }
        if session.isAddingMembers { AddMembersDialog(session: session, i18n: i18n) }
        if session.isEditingGroup, let c = session.selectedConversation { AxoBaseDialog.Host { editGroup(c) } }
        if let editing = session.customColorEditor {
            AxoBaseDialog.Host {
                CustomColorEditorDialog(initialSolid: editing.editing?.solid, initialGradient: editing.editing?.gradient,
                                        onClose: { session.customColorEditor = nil },
                                        onSave: { session.saveCustomColor($0, editing: editing) })
            }
        }
        if let messages = session.forwardSources { forward(messages) }
        if let step = session.relinkStep {
            AxoBaseDialog.Host(onDismiss: { session.relinkStep = step == .confirmDeletion ? .maybeTransfer : nil }) {
                switch step {
                case .maybeTransfer:
                    MaybeTransferModal(onDontTransfer: { session.relink() },
                                       onTransfer: { session.relinkStep = .confirmDeletion })
                case .confirmDeletion:
                    DeleteDataAndRelinkConfirmationDialog(onCancel: { session.relinkStep = .maybeTransfer },
                                                          onConfirm: { session.relinkStep = nil; session.deleteAllData() })
                }
            }
        }
        if let text = session.shareText {
            ForwardMessagesModal(drafts: [MessageForwardDraft(messageBody: text, isSticker: false, hasVoiceMessage: false, attachmentCount: 0,
                                                              attachmentsDownloaded: true)],
                                 candidateConversations: Self.forwardCandidates(session, i18n),
                                 doForwardMessages: { targets, edited in
                                     session.shareText = nil
                                     session.sendText(edited.first?.messageBody ?? text, to: targets)
                                 },
                                 onClose: { session.shareText = nil }, showCannotForwardEmptyToast: { session.toast = .cannotForwardEmptyMessage })
        }
        if session.isEditingNewGroupAvatar { AxoBaseDialog.Host { newGroupAvatar } }
        if let id = session.avatarLightboxFor, let c = session.conversation(id) {
            AvatarLightbox(avatarColor: c.color, avatarImage: session.avatarImage(c.avatar), conversationTitle: c.title, hasAvatar: c.avatar != nil,
                           isGroup: c.kind == .group, onClose: { session.avatarLightboxFor = nil })
        }
        if session.isCreatingPoll {
            AxoBaseDialog.Host {
                PollCreateModal(onClose: { session.isCreatingPoll = false }, onSendPoll: { session.createPoll($0) })
            }
        }
        if let id = session.editHistoryMessageId, let m = session.messages.first(where: { $0.id == id }) { AxoBaseDialog.Host { editHistory(m) } }
        if session.isChoosingCountry {
            AxoBaseDialog.Host {
                ChooseCountryCodeModal(countries: CountryDataSource.countries(locale: i18n.locale), onChange: { session.composeSelectedRegion = $0 },
                                       onClose: { session.isChoosingCountry = false })
            }
        }
    }

    /// `EditHistoryMessagesModal`: each version of the message, newest first.
    func editHistory(_ m: TimelineMessage) -> some View {
        let outgoing = m.direction == .outgoing
        var author = MessageProps.Author(id: outgoing ? (session.ourAci ?? "me") : (m.author ?? "unknown"),
                                         title: outgoing ? i18n("icu:you") : session.contactTitle(m.author))
        author.isMe = outgoing
        author.color = outgoing ? nil : session.contactColor(m.author)
        let group = session.conversation(m.conversationId)?.kind == .group
        let versions = m.editHistory.enumerated().map { i, v in
            var p = MessageProps(id: "\(m.id)-\(i)", direction: outgoing ? .outgoing : .incoming, author: author, text: v.body,
                                 timestamp: Date(milliseconds: v.timestamp))
            p.conversationType = group ? .group : .direct
            if outgoing { p.bubbleColor = session.bubbleColor(session.conversationColor) }
            return p
        }
        return EditHistoryMessagesModal(editHistoryMessages: versions, onClose: { session.editHistoryMessageId = nil })
    }

    /// The compose flow's avatar dialog (`LeftPaneSetGroupMetadataHelper__avatar-modal-title`).
    var newGroupAvatar: some View {
        AxoDialog.Content(size: .md) {
            AxoDialog.Header {
                AxoDialog.Title(i18n("icu:LeftPaneSetGroupMetadataHelper__avatar-modal-title"))
            }
            AvatarEditor(avatarColor: AxoTokens.Avatar.allColorNames[0], avatarImage: session.newGroupAvatar?.image, conversationTitle: session.newGroupName,
                         isGroup: true, isInsideDialog: true, userAvatarData: AvatarEditor.defaultAvatars(isGroup: true), callbacks: {
                var c = AvatarEditor.Callbacks()
                c.onCancel = { session.isEditingNewGroupAvatar = false }
                c.onSave = { new in
                    session.newGroupAvatar = new
                    session.newGroupAvatarPreview = new.flatMap { $0.image ?? SignalSession.renderAvatarImage($0) }
                    if new?.image == nil { session.newGroupPhoto = nil }
                    session.isEditingNewGroupAvatar = false
                }
                c.onPhotoPicked = { url in
                    Task { @MainActor in
                        guard let image = await session.loadNewGroupPhoto(url) else { return }
                        session.newGroupAvatar = AvatarData(id: url.path, image: image)
                        session.newGroupAvatarPreview = image
                        session.isEditingNewGroupAvatar = false
                    }
                }
                return c
            }())
        }
    }

    func editGroup(_ c: ConversationSummary) -> some View {
        EditConversationAttributesModal(avatarColor: c.color, avatarImage: session.avatarImage(c.avatar), title: c.title,
                                        groupDescription: session.details?.group?.description ?? "", initiallyEditingAvatar: session.editGroupStartsWithAvatar,
                                        requestState: session.editGroupState, userAvatarData: AvatarEditor.defaultAvatars(isGroup: true),
                                        makeRequest: { session.updateGroup($0) }, onClose: { session.isEditingGroup = false })
            .photoLoader { await session.loadGroupPhoto($0) }
    }

    /// The chats a message (or story) can be forwarded to: the unarchived ones, Note to Self titled.
    static func forwardCandidates(_ session: SignalSession, _ i18n: Localizer) -> [SearchableConversation] {
        let me = session.ourAci
        return session.conversations.filter { !$0.isArchived }.map { c in
            let isMe = c.kind == .private && c.serviceId != nil && c.serviceId == me
            let title = isMe ? i18n("icu:noteToSelf") : c.title
            let item = ContactListItemData(id: c.id, title: title, type: c.kind == .group ? .group : .direct, isMe: isMe,
                                           avatar: ConversationAvatarData(title: title, conversationType: c.kind == .group ? .group : .direct, color: c.color,
                                                                          image: isMe ? nil : session.avatarImage(c.avatar)))
            return SearchableConversation(listItem: item, activeAt: c.activeAt.map(Double.init))
        }
    }

    func forward(_ messages: [TimelineMessage]) -> some View {
        let drafts = messages.map { m in
            MessageForwardDraft(messageBody: m.body, isSticker: m.sticker != nil, hasVoiceMessage: m.content == .voiceMessage,
                                attachmentCount: m.attachments.count, attachmentsDownloaded: m.attachments.allSatisfy(\.attachment.isDownloaded))
        }
        return ForwardMessagesModal(drafts: drafts, candidateConversations: Self.forwardCandidates(session, i18n),
                                    doForwardMessages: { targets, edited in session.doForward(to: targets, drafts: edited) },
                                    onClose: { session.forwardSources = nil }, showCannotForwardEmptyToast: { session.toast = .cannotForwardEmptyMessage })
    }
}

/// AddGroupMembersModal over the contacts we can add.
struct AddMembersDialog: View {
    @Bindable var session: SignalSession
    let i18n: Localizer
    @State private var candidates: [ConversationSummary] = []

    var body: some View {
        let members = Set(session.details?.group?.membersV2.map(\.aci) ?? [])
        // Every member counts towards the size limits (upstream's memberships), contact or not.
        let candidateIds = Set(candidates.compactMap(\.serviceId))
        let inGroup = Set(candidates.filter { $0.serviceId.map(members.contains) ?? false }.map(\.id))
            .union(members.subtracting(candidateIds).map { "member:\($0)" })
        let contacts = candidates.map { c in
            ContactListItemData(id: c.id, title: c.title, titleShort: session.contactShortTitle(c.serviceId), avatar: ConversationAvatarData(title: c.title, conversationType: .direct, color: c.color,
                                                                                         image: session.avatarImage(c.avatar)))
        }
        AddGroupMembersModal(candidateContacts: contacts, conversationIdsAlreadyInGroup: inGroup,
                             groupTitle: session.selectedConversation?.title ?? "", maxGroupSize: session.groupSizeHardLimit,
                             maxRecommendedGroupSize: session.groupSizeRecommendedLimit, requestState: session.addMembersState,
                             makeRequest: { [candidates] ids in session.addMembers(conversationIds: ids, candidates: candidates) },
                             clearRequestError: { session.addMembersState = .inactive }, onClose: { session.isAddingMembers = false })
            .task { candidates = await session.addMemberCandidates() }
    }
}
