// Pure boundary between decoded database values and generated decisions.
// Keep the conversion visible as a separate routine in the signed image.
import PolicyCore

enum PolicyAdapter {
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
