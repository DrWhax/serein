import Attachments.Publication
import Media.Proofs
import Queue.Lifecycle

/-!
One message and one attachment slot, identified by message, type and signature.
A lease number names a durable job. Numbers are assigned in order of issue in the
model only. Production compares UUIDs for equality, assuming freshness across links.
-/
namespace Attachments.Handoff

structure Ticket where
  lease : Nat
  version : Nat
  path : Nat
  deriving DecidableEq, Repr

structure Slot where
  disk : Queue.Lifecycle.Store
  message : Nat
  row : Option Media.Row
  now : Nat
  version : Nat
  pending : Bool
  path : Option Nat
  lease : Option Nat
  next : Nat
  deriving DecidableEq, Repr

def Slot.media (s : Slot) : Media.Db where
  rows m := if m == s.message then s.row else none
  rel := s.path.toList.map (s.message, ·)
  now := s.now

def waiting (s : Slot) : Bool :=
  Media.live s.media s.message && s.pending && s.path.isNone

/-- AttachmentDownloads.add assigns a new lease even on a same-signature requeue. -/
def issue (s : Slot) : Slot := { s with lease := some s.next, next := s.next + 1 }

/-- The caller has already validated bytes. A cancelled operation that never enters
the writer takes no step. The writer projects its current state into Publication. -/
def accepts (s : Slot) (t : Ticket) : Bool :=
  match s.lease with
  | none => false
  | some id =>
    let before : Publication.S := {
      lease := id, version := s.version, live := Media.live s.media s.message,
      pending := s.pending && s.path.isNone, work := some (t.lease, t.version) }
    !(Publication.step before .finish).published.isEmpty

/-- replace and finish in the same transaction. If a changed source still needs
the same signature, finish arranges a fresh attempt. -/
def complete (s : Slot) (t : Ticket) : Slot :=
  if s.lease != some t.lease then s
  else if accepts s t then { s with lease := none, path := some t.path, pending := false }
  else if waiting s then issue s
  else { s with lease := none }

/-- removeAllConfiguration deletes download jobs and keeps the message and its paths. -/
def unlink (s : Slot) : Slot :=
  { s with disk := Queue.Lifecycle.clear s.disk, lease := none }

/-- prepareRelink clears downloads again before saving the replacement account. -/
def relink (s : Slot) (account : Nat) : Slot :=
  match Queue.Lifecycle.relink s.disk account with
  | none => s
  | some disk => { s with disk, lease := none }

inductive Event where
  | enqueue
  | cancel
  | source (version : Nat)
  | revoke (row : Option Media.Row)
  | tick (hours : Nat)
  | finish (t : Ticket)
  | unlink
  | relink (account : Nat)

def step (s : Slot) : Event → Slot
  | .enqueue => issue { s with pending := true }
  | .cancel => { s with pending := false, lease := none }
  | .source v => { s with version := v }
  | .revoke row => { s with row }
  | .tick n => { s with now := s.now + n }
  | .finish t => complete s t
  | .unlink => unlink s
  | .relink a => relink s a

theorem accepts_iff (s : Slot) (t : Ticket) :
    accepts s t = true ↔ s.lease = some t.lease ∧ s.version = t.version ∧
      Media.live s.media s.message = true ∧ s.pending = true ∧ s.path = none := by
  cases h : s.lease with
  | none => simp [accepts, h]
  | some id =>
    simp [accepts, h, Publication.step]
    split <;> simp <;> grind

theorem stale_unchanged (s : Slot) (t : Ticket) (stale : s.lease ≠ some t.lease) :
    complete s t = s := by simp [complete, stale]

/-- Revocation can leave a stored path. Neither a delayed publication nor the
permission query may turn it into viewable media. -/
theorem revoked_hidden (s : Slot) (t : Ticket) (p : Nat)
    (revoked : Media.live s.media s.message = false) :
    accepts s t = false ∧ (complete s t).media = s.media ∧
      Media.permits (complete s t).media s.message p = false := by
  have denied : accepts s t = false := by
    cases h : accepts s t
    · rfl
    · have live := ((accepts_iff s t).mp h).2.2.1
      rw [revoked] at live
      contradiction
  have unchanged : (complete s t).media = s.media := by
    simp only [complete, denied, waiting, revoked, Bool.false_and]
    split <;> rfl
  exact ⟨denied, unchanged, by rw [unchanged]; simp [Media.permits, revoked]⟩

theorem accepted_visible (s : Slot) (t : Ticket) (ok : accepts s t = true) :
    let after := complete s t
    after.lease = none ∧ after.pending = false ∧
      Media.permits after.media s.message t.path = true ∧
      (s.message, t.path) ∈ Media.avail after.media := by
  obtain ⟨hl, _, live, _⟩ := (accepts_iff s t).mp ok
  have eq : complete s t = { s with lease := none, path := some t.path, pending := false } := by
    rw [complete, ite_eq_right (by simp [hl]), ite_eq_left ok]
  rw [eq]
  refine ⟨rfl, rfl, ?_, Media.avail_mem.mpr ⟨?_, ?_⟩⟩
  · exact Bool.and_eq_true_iff.mpr ⟨live, by simp [Slot.media]⟩
  · simp [Slot.media]
  · exact live

theorem changed_source_requeued (s : Slot) (t : Ticket)
    (lease : s.lease = some t.lease) (pending : waiting s = true)
    (changed : s.version ≠ t.version) : complete s t = issue s := by
  have denied : accepts s t = false := by
    cases h : accepts s t
    · rfl
    · exact absurd ((accepts_iff s t).mp h).2.1 changed
  simp [complete, lease, denied, pending]

theorem unlink_preserves_media (s : Slot) :
    (unlink s).media = s.media ∧ (unlink s).lease = none ∧
      Queue.Lifecycle.resume (unlink s).disk = none := by
  exact ⟨rfl, rfl, rfl⟩

theorem relink_preserves_media (s : Slot) :
    (relink s s.disk.owner).media = s.media ∧ (relink s s.disk.owner).lease = none := by
  rw [relink, Queue.Lifecycle.same_account_relinks]
  exact ⟨rfl, rfl⟩

theorem other_account_refused (s : Slot) (a : Nat) (ne : a ≠ s.disk.owner) :
    relink s a = s := by simp [relink, Queue.Lifecycle.different_account_refused s.disk a ne]

/-- Every outstanding job at or after the boundary has a fresh lease. -/
def Fresh (cut : Nat) (s : Slot) : Prop :=
  cut ≤ s.next ∧ ∀ id, s.lease = some id → cut ≤ id

theorem Fresh.issue {cut : Nat} {s : Slot} (h : cut ≤ s.next) : Fresh cut (issue s) := by
  exact ⟨Nat.le.step h, fun i e => by cases Option.some.inj e; exact h⟩

theorem Fresh.step {cut : Nat} {s : Slot} (h : Fresh cut s) (e : Event) :
    Fresh cut (Handoff.step s e) := by
  cases e with
  | enqueue => exact Fresh.issue h.1
  | finish t =>
    simp only [Handoff.step, complete]
    split
    · exact h
    split
    · exact ⟨h.1, by simp⟩
    split
    · exact Fresh.issue h.1
    · exact ⟨h.1, by simp⟩
  | relink a =>
    simp only [Handoff.step, relink]
    split
    · exact h
    · exact ⟨h.1, by simp⟩
  | cancel | unlink => exact ⟨h.1, by simp [Handoff.step, unlink]⟩
  | source _ | revoke _ | tick _ => exact ⟨h.1, h.2⟩

theorem Fresh.run {cut : Nat} {s : Slot} (h : Fresh cut s) (es : List Event) :
    Fresh cut (es.foldl Handoff.step s) := by
  induction es generalizing s with
  | nil => exact h
  | cons e es ih => exact ih (h.step e)

theorem Fresh.rejects {cut : Nat} {s : Slot} (h : Fresh cut s) (t : Ticket)
    (old : t.lease < cut) : complete s t = s :=
  stale_unchanged s t fun eq => Nat.not_le_of_lt old (h.2 _ eq)

theorem old_inert_after_requeue (s : Slot) (t : Ticket) (old : t.lease < s.next) (es : List Event) :
    let after := es.foldl step (step s .enqueue)
    complete after t = after := by
  have h : Fresh s.next (step s .enqueue) := Fresh.issue (Nat.le_refl _)
  exact (h.run es).rejects t old

/-- No delayed writer from an earlier link can publish a path, remove a fresh job
or alter its lease, regardless of subsequent events. -/
theorem old_inert_after_unlink (s : Slot) (t : Ticket) (old : t.lease < s.next) (es : List Event) :
    let after := es.foldl step (unlink s)
    complete after t = after := by
  have h : Fresh s.next (unlink s) := ⟨Nat.le_refl _, by simp [unlink]⟩
  exact (h.run es).rejects t old

theorem old_inert_after_relink (s : Slot) (t : Ticket) (old : t.lease < s.next) (es : List Event) :
    let after := es.foldl step (relink s s.disk.owner)
    complete after t = after := by
  have h : Fresh s.next (relink s s.disk.owner) := by
    simp [Fresh, relink, Queue.Lifecycle.same_account_relinks]
  exact (h.run es).rejects t old

/-- Every attempt consumes or rotates its own lease. A superseded writer cannot
interfere with the replacement, even after the same source becomes current again. -/
theorem completed_inert (s : Slot) (t : Ticket) (issued : t.lease < s.next)
    (current : s.lease = some t.lease) (es : List Event) :
    let after := es.foldl step (complete s t)
    complete after t = after := by
  have h : Fresh s.next (complete s t) := by
    rw [complete, ite_eq_right (by simp [current])]
    split
    · exact ⟨Nat.le_refl _, by simp⟩
    split
    · exact Fresh.issue (Nat.le_refl _)
    · exact ⟨Nat.le_refl _, by simp⟩
  exact (h.run es).rejects t issued

end Attachments.Handoff
