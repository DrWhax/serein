import System.Model

namespace SereinSystem

/-- Swift times are nonnegative milliseconds. Sum saturates at Int64.max. -/
def sampleTime (previous elapsed wall : Nat) : Nat :=
  min (2^63 - 1) (max wall (previous + elapsed))

theorem time_advance (p e w : Nat) (bounded : p + e < 2^63) :
    p + e ≤ sampleTime p e w := by unfold sampleTime; omega

theorem time_no_revival (p e w deadline : Nat) (bounded : deadline < 2^63)
    (expired : deadline ≤ p) : deadline ≤ sampleTime p e w := by
  unfold sampleTime
  omega

/-- Persist only an expired deadline. No previous boot's continuous ticks
are compared to the new boot's. -/
def checkpoint (floor deadline time : Nat) :=
  if deadline ≤ time then max floor deadline else floor

theorem reboot_expired (m : Message) (floor deadline wall : Nat)
    (h : Media.Lifetime.deadline m = some deadline) (bounded : deadline < 2^63)
    (expired : deadline ≤ m.now) :
    Media.Lifetime.due { m with now := sampleTime 0 0 (max wall (checkpoint floor deadline m.now)) } = true := by
  have hd : Media.Lifetime.deadline { m with now := sampleTime 0 0 (max wall (checkpoint floor deadline m.now)) } = some deadline := h
  unfold Media.Lifetime.due
  rw [hd]
  change decide (deadline ≤ sampleTime 0 0 (max wall (checkpoint floor deadline m.now))) = true
  apply decide_eq_true
  simp only [checkpoint, if_pos expired, sampleTime]
  omega

/-- One notification slot. A token names an immutable destination and
policy snapshot. The OS may return the token arbitrarily late. -/
structure Notice where
  serial : Nat
  live : Bool
  deriving Repr

def submitNotice (s : Notice) : Notice := ⟨s.serial + 1, true⟩
def retireNotice (s : Notice) : Notice := { s with live := false }
def acceptsNotice (s : Notice) (token : Nat) (current : Bool) : Bool :=
  s.live && token == s.serial && current

theorem notice_authority (s : Notice) (t : Nat) (ok : Bool) :
    acceptsNotice s t ok = true ↔ s.live = true ∧ t = s.serial ∧ ok = true := by
  simp [acceptsNotice, and_assoc]

theorem stale_notice (s : Notice) (t : Nat) (ok : Bool) (old : t ≤ s.serial) :
    acceptsNotice (retireNotice s) t ok = false ∧
    acceptsNotice (submitNotice s) t ok = false := by
  simp [acceptsNotice, retireNotice, submitNotice]
  omega

/-- Timeouts release the UI waiter only. Ownership transfer requires every
worker to have returned, including one stalled indefinitely. -/
def canHandoff (workers : List Queue.S) : Prop := ∀ w ∈ workers, w.draining = 0

theorem drained_all (workers : List Queue.S)
    (draining : ∀ w ∈ workers, Queue.Lifecycle.Draining w)
    (ready : canHandoff workers) : ∀ w ∈ workers, w.loop = none :=
  fun w h => draining w h (ready w h)

theorem stalled_blocks (workers : List Queue.S) (w : Queue.S) (member : w ∈ workers)
    (held : w.draining ≠ 0) : ¬ canHandoff workers :=
  fun ready => held (ready w member)

/-- True means a filesystem removal must be retried. -/
def retryDelete (referenced removed : Bool) := !referenced && !removed

theorem cleanup_pending (referenced removed : Bool) :
    retryDelete referenced removed = true ↔ referenced = false ∧ removed = false := by
  simp [retryDelete]

def clockCase (line : String) : Option String := do
  let [p,e,w] := line.splitOn " " | none
  return toString (sampleTime (← p.toNat?) (← e.toNat?) (← w.toNat?))

end SereinSystem
