import System.Membership
import Send.Submission

/-! A projection of one profile-bearing, non-retraction group send to one
non-self recipient. Natural numbers stand for opaque identifiers and exact
byte equality. The input rows have already been fetched and decoded. -/
namespace SereinSystem.Rows

structure Link where
  aci : Nat
  device : Nat
  credential : Nat
  registration : Nat
  localKey : Nat
  deriving DecidableEq

structure Hold where
  owner : Link
  group : Nat
  peer : Nat
  message : Nat
  profile : Nat
  key : Nat

structure Trust where
  key : Nat
  first : Bool
  timestamp : Int
  verified : Identity.VS
  approved : Bool

structure Store where
  account : Option Link
  profile : Option Nat
  shared : Option Bool
  left : Option Bool
  ownMember : Bool
  blocked : Bool
  -- Missing revision means no loaded group state.
  group : Option Membership.State
  identity : Option Trust
  -- No row versus a present row with a nullable JSON isErased field.
  message : Option (Option Bool)
  now : Int

def decode : Option (Option Bool) → Send.Msg
  | none => .gone
  | some (some true) => .erased
  | _ => .live

def trust (now : Int) (r : Trust) : Identity.Row :=
  ⟨r.key, r.first, decide (r.timestamp > now - 5000), r.verified, r.approved⟩

def view (s : Store) (h : Hold) : Send.Submission.View :=
  let roster := if s.group.any (fun g => g.role != 0) then [h.peer] else []
  let msgs := fun id => if id = h.message then decode s.message else Send.Msg.gone
  let members := fun id => if id = h.group then roster else []
  let send : Send.S := ⟨[], [], if s.blocked then [h.group] else [], msgs, members⟩
  let who : Identity.S := { Identity.S.init with
    rows := fun id => if id = h.peer then s.identity.map (trust s.now) else none }
  ⟨send, who, .init⟩

def held (h : Hold) : Send.Submission.Held :=
  ⟨h.peer, h.key, .fresh ⟨some h.group, .content, [h.message]⟩⟩
def ctx : Send.Submission.Context := ⟨fun _ => ⟨none,.other,[]⟩, ⟨[]⟩⟩

def profileOK (s : Store) (h : Hold) : Bool :=
  decide (s.account = some h.owner) && s.profile == some h.profile &&
    s.shared == some true && !(s.left.getD false) && s.ownMember &&
    s.group.any (fun g => !g.terminated)

def allows (s : Store) (h : Hold) : Bool :=
  profileOK s h && Send.Submission.permits ctx (view s h) (held h)

/-- Independent conditions on the committed rows, including null semantics. -/
def Allowed (s : Store) (h : Hold) : Prop :=
  s.account = some h.owner ∧ s.profile = some h.profile ∧ s.shared = some true ∧
  s.left ≠ some true ∧ s.ownMember ∧ ¬s.blocked ∧
  (∃ g, s.group = some g ∧ ¬g.terminated ∧ g.role ≠ 0) ∧
  (∃ r, s.identity = some r ∧ r.key = h.key ∧ r.verified ≠ .unverified ∧
        (r.first ∨ r.approved ∨ r.timestamp ≤ s.now - 5000)) ∧
  (∃ erased, s.message = some erased ∧ erased ≠ some true)

theorem live_iff (m : Option (Option Bool)) :
    decode m = .live ↔ ∃ b, m = some b ∧ b ≠ some true := by
  rcases m with _ | (_ | (_ | _)) <;> simp [decode]

theorem trusted_iff (s : Store) (h : Hold) :
    Send.Submission.sameIdentity (view s h).identity (held h) ↔
      ∃ r, s.identity = some r ∧ r.key = h.key ∧ r.verified ≠ .unverified ∧
        (r.first ∨ r.approved ∨ r.timestamp ≤ s.now - 5000) := by
  cases hr : s.identity <;>
    simp [Send.Submission.sameIdentity, view, held, hr, trust, Identity.Row.trusted, Identity.Row.needsApproval] <;> grind

theorem member_iff (s : Store) (h : Hold) :
    Send.Submission.member (view s h).send h.peer (some h.group) ↔
      ∃ g, s.group = some g ∧ g.role ≠ 0 := by
  rw [Send.Submission.member_iff]
  cases hg : s.group <;> simp [view, hg] <;> split <;> simp_all

theorem refine (s : Store) (h : Hold) : allows s h ↔ Allowed s h := by
  have source : Send.authorized (view s h).send (.group h.group) .content [h.message] ↔
      ¬s.blocked ∧ ∃ erased, s.message = some erased ∧ erased ≠ some true := by
    cases hb : s.blocked <;> simp [Send.authorized, view, hb, Send.Content.onlyRetracts, live_iff]
  change (profileOK s h && (Send.authorized (view s h).send (.group h.group) .content [h.message] &&
    Send.Submission.member (view s h).send h.peer (some h.group) && true &&
    Send.Submission.sameIdentity (view s h).identity (held h))) = true ↔ _
  simp only [Bool.and_eq_true, source, member_iff, trusted_iff]
  cases hg : s.group <;> cases hl : s.left <;> simp [Allowed, profileOK, hg, hl] <;> grind

structure Transaction where
  live : Store
  staged : Option Store

inductive Write where
  | stage (s : Store)
  | rollback
  | commit

def change (t : Transaction) : Write → Transaction
  | .stage s => {t with staged := some s}
  | .rollback => {t with staged := none}
  | .commit => ⟨t.staged.getD t.live, none⟩

theorem isolation (t : Transaction) (s : Store) (h : Hold) :
    allows (change t (.stage s)).live h = allows t.live h ∧
    allows (change (change t (.stage s)) .rollback).live h = allows t.live h ∧
    (allows (change (change t (.stage s)) .commit).live h ↔ Allowed s h) :=
  ⟨rfl, rfl, refine s h⟩

end SereinSystem.Rows
