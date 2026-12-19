import Send.Proofs
import Identity.Proofs
import Group.Model
import Resend.Proofs

/-!
One encrypted, non-self destination at the last authorization read. The identity key and
retry snapshot are held across arbitrary changes to the database. Group updates and
multi-recipient sender-key submissions have different rules and are outside this model.
-/
namespace Send.Submission

structure Body where
  group : Option Nat
  content : Content
  ids : List Nat
  deriving DecidableEq, Repr

/-- For retries, payload.content is an opaque token for the full immutable context,
including the serialized bytes, flags, group, and ordered source IDs. The interpretation
of a token is fixed across all reads. -/
structure Context where
  decode : Nat → Body
  stories : Resend.World

inductive Source where
  | fresh (body : Body)
  | retry (device : Nat) (payload : Resend.Payload)

structure Held where
  peer : Nat
  key : Nat
  source : Source

structure View where
  send : Send.S
  identity : Identity.S
  log : Resend.S

def Held.body (h : Held) (c : Context) : Body :=
  match h.source with
  | .fresh b => b
  | .retry _ p => c.decode p.content

def Body.target (b : Body) (peer : Nat) : Target :=
  match b.group with
  | none => .direct peer
  | some g => .group g

/-- The content branch of the group plan, with the current membership and one address. -/
def member (s : Send.S) (peer : Nat) : Option Nat → Bool
  | none => true
  | some g => !(Group.planOf (s.members g) [peer] false).1.isEmpty

def sameIdentity (s : Identity.S) (h : Held) : Bool :=
  match s.rows h.peer with
  | some r => r.key == h.key && r.trusted
  | none => false

/-- The retry limiter was charged at job admission. The second lookup uses zero,
as SendLog.authorize does. There is no second charge or new selection of a payload. -/
def retryValid (c : Context) (v : View) (h : Held) : Bool :=
  match h.source with
  | .fresh _ => true
  | .retry d p =>
    !v.send.blocked h.peer && decide (Resend.answer c.stories v.log h.peer d p.ts 0 = .resend p)

def permits (c : Context) (v : View) (h : Held) : Bool :=
  let b := h.body c
  authorized v.send (b.target h.peer) b.content b.ids &&
    member v.send h.peer b.group && retryValid c v h && sameIdentity v.identity h

/-- Independent specification in terms of rows, not the combined decision procedure. -/
def Eligible (c : Context) (v : View) (h : Held) : Prop :=
  let b := h.body c
  (∃ r, v.identity.rows h.peer = some r ∧ r.key = h.key ∧
    r.verified ≠ .unverified ∧ r.needsApproval = false) ∧
  (match b.group with
    | none => v.send.blocked h.peer = false
    | some g => g ∉ v.send.blockedGroups ∧ h.peer ∈ v.send.members g) ∧
  (b.content.onlyRetracts = true ∨ ∀ i ∈ b.ids, v.send.msgs i = .live) ∧
  (match h.source with
    | .fresh _ => True
    | .retry d p => v.send.blocked h.peer = false ∧
      Resend.answer c.stories v.log h.peer d p.ts 0 = .resend p)

theorem identity_iff (s : Identity.S) (h : Held) :
    sameIdentity s h = true ↔ ∃ r, s.rows h.peer = some r ∧ r.key = h.key ∧
      r.verified ≠ .unverified ∧ r.needsApproval = false := by
  cases e : s.rows h.peer <;> simp [sameIdentity, e, Identity.Row.trusted]

theorem member_iff (s : Send.S) (a g : Nat) :
    member s a (some g) = true ↔ a ∈ s.members g := by
  have one : [a].eraseDups = [a] := rfl
  by_cases hm : a ∈ s.members g <;> simp [member, Group.planOf, one, hm]

/-- Both directions matter. A blanket refusal would satisfy the safety direction alone. -/
theorem permits_iff (c : Context) (v : View) (h : Held) :
    permits c v h = true ↔ Eligible c v h := by
  have retry : retryValid c v h = true ↔
      match h.source with
      | .fresh _ => True
      | .retry d p => v.send.blocked h.peer = false ∧
        Resend.answer c.stories v.log h.peer d p.ts 0 = .resend p := by
    cases e : h.source <;> simp [retryValid, e]
  unfold permits Eligible
  dsimp only
  simp only [Bool.and_eq_true, identity_iff, retry]
  cases hg : (h.body c).group <;>
    simp [authorized, Body.target, hg, member_iff, show member v.send h.peer none = true from rfl,
      List.all_eq_true, and_left_comm, and_comm, and_assoc]

/-- Any previous snapshot can be held, even across a new approval. Only the exact
encryption key may be submitted. A user grant for it has a matching review. -/
theorem grant_for_encryption_key (c : Context) (v : View) (h : Held)
    (reachable : Identity.Reach v.identity) (ok : permits c v h = true) :
    ∃ r, v.identity.rows h.peer = some r ∧ r.key = h.key ∧
      ((r.approved = true ∨ r.verified = .verified) →
        ∃ src, v.identity.grant h.peer = some (h.key, src) ∧
          (src = .user → ∃ x ∈ v.identity.shown, x.peer = h.peer ∧ x.key = h.key)) := by
  obtain ⟨r, hr, hk, _⟩ := ((permits_iff c v h).mp ok).1
  refine ⟨r, hr, hk, ?_⟩
  rw [← hk]
  exact (Identity.Inv.reach reachable).grant h.peer r hr

/-- A rejected or superseded peer key cannot be rescued by a retraction or a retry. -/
theorem replaced_key_refused (c : Context) (v : View) (h : Held) (r : Identity.Row)
    (row : v.identity.rows h.peer = some r) (changed : r.key ≠ h.key) :
    permits c v h = false := by
  simp [permits, sameIdentity, row, changed]

theorem live_sources (c : Context) (v : View) (h : Held) (ok : permits c v h = true)
    (carries : (h.body c).content.carries = true) :
    ∀ i ∈ (h.body c).ids, v.send.msgs i = .live := by
  rcases ((permits_iff c v h).mp ok).2.2.1 with retract | live
  · rw [onlyRetracts_carries _ retract] at carries
    contradiction
  · exact live

/-- From the last read back to a real delivery in the log model. Being present in a
snapshot at encryption time alone says nothing about authorization at submission. -/
theorem retry_provenance (c : Context) (v : View) (a k d : Nat) (p : Resend.Payload)
    (reachable : Resend.Reach c.stories v.log)
    (ok : permits c v ⟨a, k, .retry d p⟩ = true) :
    v.send.blocked a = false ∧ (p.ts, p.content, a, d) ∈ v.log.delivered ∧
    v.log.now ≤ p.ts + Resend.maxAge ∧
    (c.stories.story.contains p.content = true → Resend.listed v.log a p.ts = true) := by
  have hr : v.send.blocked a = false ∧ Resend.answer c.stories v.log a d p.ts 0 = .resend p :=
    ((permits_iff c v _).mp ok).2.2.2
  obtain ⟨hp, _, age, row⟩ := Resend.answer_logged _ _ _ _ _ _ _ hr.2
  exact ⟨hr.1, Resend.find_rows_delivered _ (Resend.reach_inv _ reachable) hp row,
    age, Resend.answer_story _ _ _ _ _ _ _ hr.2⟩

end Send.Submission
