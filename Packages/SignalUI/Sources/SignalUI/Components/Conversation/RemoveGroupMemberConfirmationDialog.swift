// Port of ts/components/conversation/RemoveGroupMemberConfirmationDialog.dom.tsx: an admin
// removes someone from a group, or removes them and has the group's messages deleted from
// their devices (asked twice; not offered to a member whose apps cannot do it).

import SignalI18n
import SwiftUI

public struct RemoveGroupMemberConfirmationDialog: View {
    enum Step { case remove, removeAndDelete, notSupported }

    let name: String
    let groupName: String
    /// `isAccessControlEnabled(accessControlAddFromInviteLink)`: the group link is on.
    let hasGroupLink: Bool
    let isGroupSuperRemoveEnabled: Bool
    /// `capabilities.adminRemoveAndDelete`
    let memberCanDeleteData: Bool
    let onClose: () -> Void
    let onRemove: (_ deleteData: Bool) -> Void
    @State private var step: Step
    @Environment(\.i18n) var i18n

    public init(name: String, groupName: String, hasGroupLink: Bool, isGroupSuperRemoveEnabled: Bool, memberCanDeleteData: Bool,
                onClose: @escaping () -> Void, onRemove: @escaping (_ deleteData: Bool) -> Void) {
        self.init(name: name, groupName: groupName, hasGroupLink: hasGroupLink, isGroupSuperRemoveEnabled: isGroupSuperRemoveEnabled,
                  memberCanDeleteData: memberCanDeleteData, step: .remove, onClose: onClose, onRemove: onRemove)
    }

    init(name: String, groupName: String, hasGroupLink: Bool, isGroupSuperRemoveEnabled: Bool, memberCanDeleteData: Bool, step: Step,
         onClose: @escaping () -> Void, onRemove: @escaping (_ deleteData: Bool) -> Void) {
        self.name = name
        self.groupName = groupName
        self.hasGroupLink = hasGroupLink
        self.isGroupSuperRemoveEnabled = isGroupSuperRemoveEnabled
        self.memberCanDeleteData = memberCanDeleteData
        self.onClose = onClose
        self.onRemove = onRemove
        _step = State(initialValue: step)
    }

    func text(_ key: String, _ component: String, _ value: String) -> String {
        i18n.richText(key, [component: .element(component)]).plain([component: bidiIsolate(value)])
    }

    public var body: some View {
        switch step {
        case .remove:
            AxoConfirmDialog.Root(title: text("icu:RemoveGroupMemberConfirmation__title", "name", name),
                                  description: i18n(hasGroupLink ? "icu:RemoveGroupMemberConfirmation__description--with-link"
                                                    : "icu:RemoveGroupMemberConfirmation__description-2")) {
                AxoConfirmDialog.Cancel(i18n("icu:cancel"), action: onClose)
                if isGroupSuperRemoveEnabled {
                    AxoConfirmDialog.Action(i18n("icu:RemoveGroupMemberConfirmation__remove-and-delete-data-button"), variant: .subtleDestructive) {
                        step = .removeAndDelete
                    }
                }
                AxoConfirmDialog.Action(i18n("icu:RemoveGroupMemberConfirmation__remove-button"), variant: .subtleDestructive) {
                    onClose()
                    onRemove(false)
                }
            }
        case .removeAndDelete:
            AxoConfirmDialog.Root(title: text("icu:RemoveGroupMemberConfirmation__title--super-remove", "name", name),
                                  description: text("icu:RemoveGroupMemberConfirmation__description--super-remove", "groupName", groupName)) {
                AxoConfirmDialog.Cancel(i18n("icu:cancel")) { step = .remove }
                AxoConfirmDialog.Action(i18n("icu:RemoveGroupMemberConfirmation__remove-and-delete-data-button"), variant: .subtleDestructive) {
                    guard memberCanDeleteData else { return step = .notSupported }
                    onClose()
                    onRemove(true)
                }
            }
        case .notSupported:
            let message = i18n("icu:RemoveGroupMemberConfirmation__super-remove-not-supported-text")
            AxoAlertDialog.Content {
                AxoAlertDialog.Title(message, screenReaderOnly: true)
                AxoAlertDialog.Body { AxoAlertDialog.Description(message) }
                AxoAlertDialog.Footer {
                    AxoAlertDialog.Ok(i18n("icu:ok")) { step = .removeAndDelete }
                }
            }
        }
    }
}
