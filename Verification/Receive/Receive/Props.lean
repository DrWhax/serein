import Receive.Model

/-!
# The properties

`authorized` says, without mentioning how `judge` decides, what must be true of the permissions
for an envelope to have been let in. The step checks are run by the explorer after every step and
proved in `Proofs.lean`.
-/

namespace Receive

def Verdict.accepted : Verdict → Bool
  | .accept _ _ => true
  | _ => false

/-- Both we and the sender are members of `g`, which is neither terminated nor blocked, and only
its administrators post when it is announcement-only. -/
def postable (p : Perms) (g a : Nat) : Bool :=
  !p.blockedGroups.contains g && (p.group g).any fun st =>
    st.members.contains 0 && st.members.contains a && !st.terminated && (!st.announce || st.admins.contains a)

/-- What has to hold for an envelope let into chat `c`, with a delivery receipt or not. -/
def authorized (p : Perms) (m : Msg) (c : Conv) (receipt : Bool) : Bool :=
  -- Encrypted, or only a retry request.
  (m.encrypted || m.kind == .retry) &&
  -- Nothing from a blocked contact.
  (m.src == 0 || !isBlocked p m.src) &&
  -- Sync messages are ours, and only they.
  ((m.kind == .sync) == (m.kind == .sync && m.src == 0)) &&
  (!(m.kind == .message || m.kind == .update) || m.src != 0) &&
  -- The chat is the sender's own, or the group the message names, where they may post.
  (match c with
    | .direct a => a == m.src
    | .group g => m.group.any (·.1 == g) && !p.blockedGroups.contains g && (p.group g).isSome) &&
  (!(m.kind == .message || m.kind == .update || m.kind == .story) ||
    match m.group with
    | some (g, _) => c == .group g && postable p g m.src
    | none => c == .direct m.src) &&
  (!(m.kind == .typing) || match m.group with
    | some (g, _) => (p.group g).any fun st => st.members.contains 0 && st.members.contains m.src && !st.terminated
    | none => true) &&
  -- A story needs stories on, and outside a group our profile shared with its sender.
  (!(m.kind == .story) || (m.src == 0 || !p.storiesOff) && (m.group.isSome || p.shares.contains m.src)) &&
  -- What came without our access key is a story, a group story reply or a delete.
  (!m.storyFlag || m.kind == .story || m.delete || m.reply && m.group.isSome) &&
  -- A receipt tells the sender we are here: only for a sealed message in an accepted chat.
  (!receipt || m.kind == .message && m.sealed && isAccepted p c)

def allowed (d : Done) : Bool :=
  match d.verdict with
  | .accept c r => authorized d.perms d.msg c r
  | .refresh _ => false
  | _ => true

def newDone (s s' : S) : List Done := s'.done.take (s'.done.length - s.done.length)

/-- **Judged on the permissions of that moment**: whatever was true when the envelope arrived, was
cached or waited for its group, what ends in a step was judged on the permissions then, and let in
only if authorized. -/
def judgedNow (s : S) (_ : Ev) (s' : S) : Bool :=
  (newDone s s').all fun d => d.perms == s.perms && allowed d && s.waiting.isNone

/-- **A group message is not judged on an older group than it names**, unless the group has been
refreshed for it, or could not be `refreshAttempts` times. -/
def notOnOldGroup (s : S) (_ : Ev) (s' : S) : Bool :=
  (newDone s s').all fun d =>
    !(d.verdict.accepted && (d.msg.kind == .message || d.msg.kind == .update || d.msg.kind == .story)) ||
      match d.msg.group with
      | some (g, rev) => (d.perms.group g).any (fun st => decide (rev ≤ st.rev)) || s.fresh == some d.msg.id ||
          s.queue.any fun e => e.msg.id == d.msg.id && decide (refreshAttempts < e.attempts)
      | none => true

/-- **Each envelope ends once**, and **none is lost**: it is cached or it has ended. -/
def endsOnce (_ : S) (_ : Ev) (s' : S) : Bool :=
  let ids := s'.queue.map (·.msg.id) ++ s'.done.map (·.msg.id)
  ids.length == s'.next && (List.range s'.next).all fun i => ids.count i == 1

def stepChecks : List (String × (S → Ev → S → Bool)) :=
  [("judged-now", judgedNow), ("not-on-old-group", notOnOldGroup), ("ends-once", endsOnce)]

end Receive
