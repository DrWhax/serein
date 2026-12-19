// 8.39's "remove and delete messages": the timeline's wording, and the dialogs' texts.

import SignalI18n
import Testing
@testable import SignalUI

@MainActor
@Suite struct GroupSuperRemoveTests {
    let i18n = Localizer(locale: "en")

    func text(_ detail: GroupV2ChangeDetail, from: String?, admin: Bool = false) -> String {
        let names = ["alice": "Alice", "bob": "Bob"]
        return GroupChangeRenderer(i18n: i18n, ourAci: "us", ourPni: nil, areWeAdmin: admin, renderContact: { CSSTextRun("\u{2068}\(names[$0] ?? $0)\u{2069}") })
            .render(GroupV2ChangeModel(from: from, details: [detail])).map { $0.text.map(\.text).joined() }.joined()
    }

    @Test func removals() {
        let us = GroupV2ChangeDetail(type: "member-remove", aci: "us", deleteData: true), bob = GroupV2ChangeDetail(type: "member-remove", aci: "bob", deleteData: true)
        let plain = GroupV2ChangeDetail(type: "member-remove", aci: "bob")
        #expect(text(us, from: "alice") == i18n("icu:GroupV2--member-remove-super--you--other", ["adminName": .string("Alice")]))
        #expect(text(bob, from: "us") == i18n("icu:GroupV2--member-remove-super--other--you", ["memberName": .string("Bob")]))
        let both: [String: I18nArgument] = ["adminName": .string("Alice"), "memberName": .string("Bob")]
        #expect(text(bob, from: "alice", admin: true) == i18n("icu:GroupV2--member-super-remove--other--other", both))
        // Not an admin: the usual text.
        #expect(text(bob, from: "alice") == i18n("icu:GroupV2--member-remove--other--other", both))
        #expect(text(plain, from: "alice", admin: true) == i18n("icu:GroupV2--member-remove--other--other", both))
    }

    @Test func endings() {
        let end = GroupV2ChangeDetail(type: "terminated", deleteData: true)
        #expect(text(end, from: "us") == i18n("icu:GroupV2--terminated-super--you"))
        #expect(text(end, from: "alice") == i18n("icu:GroupV2--terminated-super--other", ["memberName": .string("Alice")]))
        #expect(text(GroupV2ChangeDetail(type: "terminated"), from: "us") == i18n("icu:GroupV2--terminated--you"))
        #expect(text(end, from: nil) == i18n("icu:GroupV2--terminated--unknown"))
    }

    @Test func dialogTextsNameWhoAndWhich() {
        let dialog = RemoveGroupMemberConfirmationDialog(name: "Bob", groupName: "Club", hasGroupLink: false, isGroupSuperRemoveEnabled: true,
                                                         memberCanDeleteData: true, onClose: {}, onRemove: { _ in })
        #expect(dialog.text("icu:RemoveGroupMemberConfirmation__title", "name", "Bob").contains("Bob"))
        #expect(dialog.text("icu:RemoveGroupMemberConfirmation__description--super-remove", "groupName", "Club").contains("Club"))
    }

    /// Who cannot delete: us first, then by name.
    @Test func membersWithoutDeletion() {
        func member(_ id: String, _ title: String, me: Bool = false, can: Bool = false) -> GroupV2Membership {
            var m = GroupV2Membership(id: id, avatar: ConversationAvatarData(title: title, conversationType: .direct), isMe: me)
            m.canDeleteGroupData = can
            return m
        }
        let actions = ConversationDetailsActions(conversationId: "1", conversationTitle: "Club", isGroup: true, memberships: [
            member("a", "Zoe"), member("b", "Anna"), member("c", "Carl", can: true), member("d", "Me", me: true),
        ])
        #expect(actions.membersWithoutDeletion.map(\.id) == ["d", "b", "a"])
    }
}
