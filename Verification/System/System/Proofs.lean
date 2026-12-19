import System.Model

namespace SereinSystem

/-- At most one grant can be spent. A grant only exists after erasure, and a
presentation can never leave a second grant behind. -/
def Safe (s : State) : Prop :=
  s.shown ≤ 1 ∧
  (s.shown = 1 → s.disk.message.phase ≠ .unopened) ∧
  (s.stage = .granted → s.shown = 0 ∧ s.disk.message.phase = .consumed) ∧
  (s.stage = .visible → s.shown = 1 ∧ s.disk.message.phase = .consumed)

theorem write_safe (s : State) (h : Safe s) (r : Result) : Safe (write s r) := by
  unfold Safe at *
  unfold write
  split
  · rename_i ok
    have ready : s.disk.message.phase = .unopened := by simp [eligible] at ok; exact ok.1.2
    have notOne : s.shown ≠ 1 := fun one => h.2.1 one ready
    have zero : s.shown = 0 := by have small := h.1; omega
    cases r <;> simp [consumed, Media.Lifetime.step, ready, zero]
  · simp; grind

theorem step_safe (s : State) (h : Safe s) (e : Event) : Safe (step s e) := by
  cases e with
  | write t r =>
    simp only [step]
    split
    · exact write_safe s h r
    · exact h
  | syncOpen =>
    simp only [Safe, step, Media.Lifetime.step] at *
    split <;> simp_all <;> grind
  | advance n | remove => simp [Safe, step, Media.Lifetime.step] at * <;> grind
  | _ =>
    simp only [Safe, step] at *
    repeat' split
    all_goals simp_all <;> grind

theorem reachable_safe {s : State} (h : Reach s) : Safe s := by
  induction h with
  | init => simp [Safe, initial]
  | next e _ ih => exact step_safe _ ih e

theorem run_reachable {s : State} (h : Reach s) (es : List Event) : Reach (run s es) := by
  induction es generalizing s with
  | nil => exact h
  | cons e _ ih => exact ih (Reach.next e h)

theorem at_most_one (d : Disk) (es : List Event) : (run (initial d) es).shown ≤ 1 :=
  (reachable_safe (run_reachable (.init d) es)).1

theorem write_preserves_count (s : State) (r : Result) : (write s r).shown = s.shown := by
  cases r <;> simp only [write] <;> split <;> rfl

theorem presentation_origin (s : State) (e : Event) (h : Reach s)
    (posted : (step s e).shown ≠ s.shown) :
    e = .present s.token ∧ s.stage = .granted ∧ s.shown = 0 ∧
    s.disk.message.phase = .consumed ∧ s.disk.account.credentials = true ∧
    Media.Lifetime.due s.disk.message = false ∧ (step s e).stage = .visible := by
  have inv := reachable_safe h
  cases e <;> simp only [step] at posted ⊢
  all_goals repeat' split at posted
  all_goals simp [write_preserves_count] at posted
  all_goals simp [Safe] at inv; grind

theorem write_atomic (s : State) (r : Result) :
    (write s r).disk = s.disk ∨ (write s r).disk = consumed s.disk := by
  cases r <;> simp only [write] <;> split <;> simp

theorem interrupted (s : State) (r : Result) (interrupted : r ≠ .committed) :
    (write s r).stage = .idle ∧ (write s r).shown = s.shown := by
  cases r <;> first | contradiction | unfold write; split <;> simp

theorem crash_boundaries (s : State) (ok : eligible s.disk = true) :
    (write s .crashBefore).disk = s.disk ∧
    (write s .rollback).disk = s.disk ∧
    (write s .crashAfter).disk = (write s .committed).disk ∧
    (write s .crashAfter).disk.message.phase = .consumed := by
  have ready : s.disk.message.phase = .unopened := by simp [eligible] at ok; exact ok.1.2
  simp [write, ok, consumed, Media.Lifetime.step, ready]

theorem grant_iff (s : State) (r : Result) :
    (write s r).stage = .granted ↔ r = .committed ∧ eligible s.disk = true := by
  cases r <;> cases h : eligible s.disk <;> simp [write, h]

theorem grant_origin (s : State) (e : Event) (before : s.stage ≠ .granted)
    (after : (step s e).stage = .granted) :
    e = .write s.token .committed ∧ s.stage = .ready ∧ eligible s.disk = true ∧
      (step s e).disk = consumed s.disk := by
  cases e <;> simp only [step] at after ⊢
  all_goals repeat' split at after
  all_goals try contradiction
  all_goals simp_all [write] <;> grind

/-- Durable consumption is terminal even if the app stops before presentation. -/
theorem consumed_stays_closed (s : State) (e : Event) (spent : s.disk.message.phase ≠ .unopened) :
    (step s e).disk.message.phase ≠ .unopened := by
  cases e <;> simp only [step, write, consumed, Media.Lifetime.step]
  all_goals repeat' split
  all_goals simp_all

theorem crash_after_no_retry (s : State) (ok : eligible s.disk = true) (es : List Event) :
    (run (write s .crashAfter) es).shown = s.shown := by
  suffices ∀ (t : State), t.disk.message.phase ≠ .unopened → t.stage = .idle →
      (run t es).shown = t.shown by
    have h := (crash_boundaries s ok).2.2.2
    rw [this _ (by simp [h]) (by simp [write, ok]), write_preserves_count]
  intro t spent idle
  induction es generalizing t with
  | nil => rfl
  | cons e es ih =>
    have stable : (step t e).stage = .idle ∧ (step t e).shown = t.shown := by
      cases e <;> simp [step, idle, eligible, spent] <;> split <;> simp [idle]
    exact (ih _ (consumed_stays_closed t e spent) stable.1).trans stable.2

theorem no_access_after_commit (s : State) (ok : eligible s.disk = true)
    (es : List Media.Lifetime.Event) :
    Media.permits (Media.Lifetime.db (es.foldl Media.Lifetime.step (write s .committed).disk.message)) 0 0 = false := by
  have ready : s.disk.message.phase = .unopened := by simp [eligible] at ok; exact ok.1.2
  simp only [write, ok, ite_true, consumed]
  exact (Media.Lifetime.first_open_wins _ .local es ready).2

/-- A retired operation either has an older token or is the operation that has
just been closed. A new request always allocates a strictly larger token. -/
def Retired (s : State) (t : Nat) := t < s.token ∨ (t = s.token ∧ s.stage = .idle)

theorem retire_close (s : State) : Retired (step s .close) s.token := by simp [Retired, step]

theorem retire_unlink (s : State) :
    Retired (step s .unlink) s.token ∧ (step s .unlink).disk.account.credentials = false := by
  simp [Retired, step, Queue.Lifecycle.clear]

theorem retired_step (s : State) (e : Event) (t : Nat) (old : Retired s t) :
    Retired (step s e) t := by
  unfold Retired at *
  cases e <;> simp only [step, write]
  all_goals repeat' split
  all_goals simp_all <;> grind

theorem retired_run (s : State) (es : List Event) (t : Nat) (old : Retired s t) :
    Retired (run s es) t := by
  induction es generalizing s with
  | nil => exact old
  | cons e _ ih => exact ih _ (retired_step s e t old)

theorem retired_ignored (s : State) (t : Nat) (old : Retired s t) (ok : Bool) (r : Result) :
    step s (.decoded t ok) = s ∧ step s (.write t r) = s ∧ step s (.present t) = s := by
  unfold Retired at old
  rcases old with earlier | ⟨eq, idle⟩
  · simp [step, Nat.ne_of_lt earlier]
  · simp [step, eq, idle]

/-- A concrete progress condition. From any eligible idle state, a matching
decode, successful writer and prompt presentation suffice, without scheduler fairness. -/
theorem progress (s : State) (idle : s.stage = .idle) (ok : eligible s.disk = true) :
    let t := s.token + 1
    let final := run s [.begin, .decoded t true, .write t .committed, .present t]
    final.stage = .visible ∧ final.shown = s.shown + 1 := by
  have details := ok
  simp [eligible] at details
  have live := (Media.Lifetime.available_iff _).mp details.2
  have onTime : Media.Lifetime.due { s.disk.message with phase := .consumed } = false := live.2
  simp [run, step, write, ok, idle, consumed, Media.Lifetime.step, details.1.1, details.1.2, onTime]

end SereinSystem
