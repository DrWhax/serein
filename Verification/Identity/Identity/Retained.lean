import Identity.Proofs
import Queue.Lifecycle

/-!
A safety-number action may be retained by the UI after the original Messenger
stops being current. In this model s.aci and s.ourKey belong to that Messenger,
while the peer rows, notices and jobs in s are read from the database at commit.
The active account in the same transaction is described separately by disk and key.
-/
namespace Identity.Retained

open Queue.Lifecycle (Store clear relink)

inductive Action where
  | approveBatch (xs : List Snap)
  | toggle (x : Snap) (verified : Bool)

def Action.reviews : Action → List Snap
  | .approveBatch xs => xs
  | .toggle x _ => [x]

def current (disk : Store) (key : Nat) (s : S) : Bool :=
  disk.credentials && disk.owner == s.aci && key == s.ourKey

/-- Validate the active account and the entire action in one writer transaction.
approveIdentities([]) has no identities to validate and performs no writes. -/
def commit (disk : Store) (key : Nat) (s : S) (a : Action) : S :=
  if a.reviews.isEmpty || current disk key s then
    match a with
    | .approveBatch xs => approve xs s
    | .toggle x b => setVer x b s
  else { s with last := .stale }

/-- Independently state which identities must agree at the time of the write. -/
def Authorized (disk : Store) (key : Nat) (s : S) (a : Action) : Prop :=
  ∀ x ∈ a.reviews, disk.credentials = true ∧ disk.owner = s.aci ∧ key = s.ourKey ∧
    x.aci = s.aci ∧ x.ourKey = s.ourKey ∧ ∃ r, s.rows x.peer = some r ∧ r.key = x.key

theorem peer_iff (s : S) (x : Snap) :
    valid s x = true ↔ x.aci = s.aci ∧ x.ourKey = s.ourKey ∧
      ∃ r, s.rows x.peer = some r ∧ r.key = x.key := by
  cases h : s.rows x.peer <;> simp [valid, h, and_assoc]

theorem authorized_iff (disk : Store) (key : Nat) (s : S) (a : Action) :
    Authorized disk key s a ↔ (a.reviews.isEmpty || current disk key s) = true ∧
      a.reviews.all (valid s) = true := by
  unfold Authorized
  cases h : a.reviews with
  | nil => simp
  | cons x xs =>
    simp only [List.isEmpty_cons, Bool.false_or, current, Bool.and_eq_true, beq_iff_eq,
      List.all_eq_true, peer_iff]
    constructor
    · intro auth
      obtain ⟨on, owner, localKey, _⟩ := auth x (by simp)
      exact ⟨⟨⟨on, owner⟩, localKey⟩, fun y hy => (auth y hy).2.2.2⟩
    · rintro ⟨⟨⟨on, owner⟩, localKey⟩, peers⟩ y hy
      exact ⟨on, owner, localKey, peers y hy⟩

theorem outcome_iff (disk : Store) (key : Nat) (s : S) (a : Action) :
    (commit disk key s a).last = .ok ↔ Authorized disk key s a := by
  rw [authorized_iff]
  unfold commit
  split
  · rename_i active
    rw [and_iff_right active]
    cases a with
    | approveBatch xs =>
      simp only [Action.reviews, approve]
      split <;> simp_all
    | toggle x b =>
      cases b <;> cases hx : valid s x <;> cases hr : s.rows x.peer <;>
        simp [Action.reviews, setVer, hx, hr] <;> split <;> rfl
  · rename_i inactive
    simp [inactive]

/-- Equality of the entire model except the result, including all pending syncs,
notices and grants. Even a stale last entry prevents changes to earlier peers. -/
theorem refused_unchanged (disk : Store) (key : Nat) (s : S) (a : Action)
    (bad : ¬ Authorized disk key s a) :
    commit disk key s a = { s with last := .stale } := by
  rw [authorized_iff] at bad
  unfold commit
  split
  · rename_i active
    have invalid : a.reviews.all (valid s) = false := by
      cases h : a.reviews.all (valid s)
      · rfl
      · exact absurd ⟨active, h⟩ bad
    cases a with
    | approveBatch xs => exact approve_stale invalid
    | toggle x b =>
      simp [Action.reviews] at invalid
      simp [setVer, invalid]
  · rfl

theorem empty_noop (disk : Store) (key : Nat) (s : S) :
    commit disk key s (.approveBatch []) = { s with last := .ok } := by
  simp [commit, Action.reviews, approve]

theorem approved_rows (disk : Store) (key : Nat) (s : S) (xs : List Snap) (q : Nat)
    (ok : (commit disk key s (.approveBatch xs)).last = .ok) :
    (commit disk key s (.approveBatch xs)).rows q =
      if xs.any (·.peer == q) then (s.rows q).map approveRow else s.rows q := by
  obtain ⟨active, validAll⟩ := (authorized_iff ..).mp ((outcome_iff ..).mp ok)
  rw [commit, ite_eq_left active]
  exact approve_rows validAll q

/-- The queued sync for a successful toggle carries exactly the reviewed key.
An already matching setting leaves the job list intact. -/
theorem toggle_sync (disk : Store) (key : Nat) (s : S) (x : Snap) (b : Bool)
    (ok : (commit disk key s (.toggle x b)).last = .ok) :
    ∃ r, s.rows x.peer = some r ∧ r.key = x.key ∧
      (commit disk key s (.toggle x b)).jobs =
        if r.verified == (if b then VS.verified else .dflt) then s.jobs
        else s.jobs ++ [⟨x.peer, x.key, b⟩] := by
  have auth := (outcome_iff ..).mp ok
  obtain ⟨active, good⟩ := (authorized_iff ..).mp auth
  simp [Action.reviews] at good
  obtain ⟨_, _, r, row, reviewed⟩ := (peer_iff ..).mp good
  refine ⟨r, row, reviewed, ?_⟩
  rw [commit, ite_eq_left active]
  cases b <;> simp [setVer, good, row] <;> split <;> rfl

theorem inactive_refused (disk : Store) (key : Nat) (s : S) (a : Action)
    (someReview : a.reviews ≠ []) (inactive : current disk key s = false) :
    commit disk key s a = { s with last := .stale } := by
  simp [commit, inactive, someReview]

theorem unlink_refused (disk : Store) (key : Nat) (s : S) (a : Action)
    (someReview : a.reviews ≠ []) :
    commit (clear disk) key s a = { s with last := .stale } :=
  inactive_refused _ _ _ _ someReview (by simp [clear, current])

theorem replacement_refused (next : Store) (key : Nat) (s : S) (a : Action)
    (changed : next.owner ≠ s.aci ∨ key ≠ s.ourKey)
    (someReview : a.reviews ≠ []) :
    commit next key s a = { s with last := .stale } := by
  apply inactive_refused _ _ _ _ someReview
  rcases changed with owner | localKey
  · simp [current, owner]
  · simp [current, localKey]

/-- Compose the successful queue handoff with the next retained review transaction. -/
theorem handoff_refused (d next : Store) (q : Queue.S) (es : List Queue.Ev)
    (hr : Queue.Reach q) (ok : Queue.Lifecycle.handoff d q es .unlink = some next)
    (key : Nat) (s : S) (a : Action) (someReview : a.reviews ≠ []) :
    (Queue.run (Queue.stopAndWait q) es).loop = none ∧
    commit next key s a = { s with last := .stale } := by
  obtain ⟨quiet, noResume, _⟩ := Queue.Lifecycle.unlink_cuts_over d hr es next ok
  refine ⟨quiet, inactive_refused _ _ _ _ someReview ?_⟩
  cases hc : next.credentials <;> simp_all [Queue.Lifecycle.resume, current]

/-- Identity validation compares the ACI and public key. It is intentionally
independent of password, device and generation if the identities still match. -/
theorem same_identity_relink (disk : Store) (s : S) (a : Action)
    (owner : disk.owner = s.aci) (next : Store)
    (linked : relink disk disk.owner = some next) :
    commit next s.ourKey s a =
      match a with
      | .approveBatch xs => approve xs s
      | .toggle x b => setVer x b s := by
  rw [Queue.Lifecycle.same_account_relinks] at linked
  cases linked
  simp [commit, current, owner]

end Identity.Retained
