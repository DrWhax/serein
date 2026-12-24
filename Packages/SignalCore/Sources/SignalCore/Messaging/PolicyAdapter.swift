// Pure boundary between decoded database values and generated decisions.
// Keep the conversion visible as a separate routine in the signed image.
import PolicyCore

enum PolicyAdapter {
    enum Authorization { case allow, refuse }
    enum ProfileAction { case include, redact, refuse }

    // Distinguish the actual caller's enum tag from the policy's Boolean.
    @inline(never)
    static func reviewIdentity(activeAccount: Bool, activeKey: Bool, reviewAccount: Bool,
                               reviewKey: Bool, peerKey: Bool) -> Authorization {
        Transitions.reviewIdentity(activeAccount: activeAccount, activeKey: activeKey, reviewAccount: reviewAccount,
                                   reviewKey: reviewKey, peerKey: peerKey) ? .allow : .refuse
    }

    @inline(never)
    static func submitIdentity(sameKey: Bool, needsApproval: Bool, blocked: Bool) -> Authorization {
        Transitions.submitIdentity(sameKey: sameKey, needsApproval: needsApproval, blocked: blocked) ? .allow : .refuse
    }

    @inline(never)
    static func profileAction(permitted: Bool, replay: Bool, required: Bool) -> ProfileAction {
        if permitted { return .include }
        return replay || required ? .refuse : .redact
    }

    /// Keep removal of the staged marker tied to the same sharing decision.
    @inline(never)
    static func response(_ request: Transitions.Request)
        -> (blocked: Bool?, sharing: Bool?, remove: Bool, report: Bool, clearStage: Bool)
    {
        let decision = Transitions.response(request)
        return (decision.blocked, decision.sharing, decision.remove, decision.report, decision.sharing == true)
    }

    @inline(never)
    static func deletion(terminated: Bool?, admin: Bool, isAdmin: Bool?, author: Bool) -> Bool {
        Transitions.deletion(terminated: terminated == true, admin: admin, isAdmin: isAdmin == true, author: author)
    }

    @inline(never)
    static func reaction(deleted: Bool, single: Bool?, local: Bool, same: Bool, member: Bool, blocked: Bool) -> Bool {
        Transitions.reaction(deleted: deleted, single: single ?? false, local: local, same: same,
                             member: member, blocked: blocked)
    }

    @inline(never)
    static func receipt(skipped: Bool, current: UInt8, incoming: UInt8) -> Bool {
        Transitions.receipt(skipped: skipped, later: incoming > current)
    }

    @inline(never)
    static func profile(owner: Bool, key: Bool, sharing: Bool?, blocked: Bool, hidden: Bool) -> Bool {
        VerifiedPolicy.profile(owner: owner, key: key, sharing: sharing == true, blocked: blocked, hidden: hidden)
    }
}
