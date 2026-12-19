import Media.Proofs

/-!
One stored incoming message, its attachment, and an optional independent live
message sharing that file. An open is the storage transaction only. Successful
erasure is separate from permission to fetch media or to present decoded pixels.
-/
namespace Media.Lifetime

inductive Phase | ordinary | unopened | consumed | deleted
  deriving DecidableEq, Repr

structure State where
  phase : Phase
  seconds : Nat
  started : Option Nat
  now : Nat
  shared : Bool
  deriving DecidableEq, Repr

inductive Source | local | linked
  deriving DecidableEq, Repr

inductive Event
  | startTimer
  | advance (ms : Nat)
  | openOnce (source : Source)
  | sweep
  | delete
  | restart
  deriving DecidableEq, Repr

/-- A zero timer or an incoming message whose timer has not started has no
deadline. Times are milliseconds. After deletion the timer is ghost history. -/
def deadline (s : State) : Option Nat :=
  if s.seconds == 0 then none else s.started.map (· + s.seconds * 1000)

def due (s : State) : Bool := (deadline s).any (· ≤ s.now)

def attached (s : State) : Bool := s.phase == .ordinary || s.phase == .unopened

/-- Message 0 owns the reference. Message 1 may independently refer to path 0. -/
def db (s : State) : Db where
  rows m := if m == 0 then
    if s.phase == .deleted then none else some ⟨s.phase == .consumed, deadline s⟩
    else if m == 1 && s.shared then some ⟨false, none⟩ else none
  rel := (if attached s then [(0, 0)] else []) ++ (if s.shared then [(1, 0)] else [])
  now := s.now

def step (s : State) : Event → State
  | .startTimer =>
    if s.phase != .deleted && s.seconds > 0 && s.started.isNone then
      { s with started := some s.now }
    else s
  | .advance ms => { s with now := s.now + ms }
  | .openOnce _ =>
    if s.phase == .unopened then { s with phase := .consumed } else s
  | .sweep => if due s then { s with phase := .deleted } else s
  | .delete => { s with phase := .deleted }
  | .restart => s

/-- Record which transaction actually erased a previously unopened row. -/
def wins (s : State) (e : Event) : Bool :=
  s.phase == .unopened && (step s e).phase == .consumed

def successes (s : State) : List Event → Nat
  | [] => 0
  | e :: es => (if wins s e then 1 else 0) + successes (step s e) es

theorem first_read (s : State) (present : s.phase ≠ .deleted) (timed : s.seconds > 0)
    (waiting : s.started = none) :
    deadline s = none ∧ deadline (step s .startTimer) = some (s.now + s.seconds * 1000) := by
  simp [deadline, step, present, timed, waiting, Nat.ne_of_gt timed]

theorem disabled (s : State) (off : s.seconds = 0) :
    deadline s = none ∧ step s .startTimer = s ∧ step s .sweep = s := by
  simp [step, due, deadline, off]

theorem timer_fixed (s : State) (es : List Event) (t : Nat) (started : s.started = some t) :
    (es.foldl step s).started = some t ∧ (es.foldl step s).seconds = s.seconds := by
  induction es generalizing s with
  | nil => exact ⟨started, rfl⟩
  | cons e es ih =>
    have stable : (step s e).started = some t ∧ (step s e).seconds = s.seconds := by
      cases e <;> simp [step, started] <;> split <;> simp [started]
    exact ⟨(ih _ stable.1).1, (ih _ stable.1).2.trans stable.2⟩

theorem no_extension (s : State) (es : List Event) (t : Nat) (started : s.started = some t) :
    deadline (es.foldl step s) = deadline s := by
  obtain ⟨stamp, seconds⟩ := timer_fixed s es t started
  simp only [deadline, stamp, seconds, started]

theorem available_iff (s : State) :
    permits (db s) 0 0 = true ↔ attached s = true ∧ due s = false := by
  unfold permits live due
  cases h : s.phase <;> cases hd : deadline s <;> cases hs : s.shared <;>
    simp [db, attached, h, hd, hs]

theorem sharing (s : State) :
    permits (db s) 1 0 = s.shared ∧
      permitsAny (db s) 0 = (permits (db s) 0 0 || s.shared) := by
  cases h : s.phase <;> cases hs : s.shared <;>
    simp [permits, permitsAny, live, db, attached, h, hs]

theorem deadline_revokes (s : State) (t : Nat) (date : deadline s = some t)
    (elapsed : t ≤ s.now) :
    permits (db s) 0 0 = false ∧ (step s .sweep).phase = .deleted := by
  have expired : due s = true := by simp [due, date, elapsed]
  have no : permits (db s) 0 0 ≠ true := fun yes => by
    have := ((available_iff s).mp yes).2
    simp [expired] at this
  exact ⟨by simpa using no, by simp [step, expired]⟩

theorem sweep_iff (s : State) (present : s.phase ≠ .deleted) :
    (step s .sweep).phase = .deleted ↔ ∃ t, deadline s = some t ∧ t ≤ s.now := by
  cases h : deadline s <;> simp [step, due, h, present] <;> split <;> simp_all

theorem sweep_idempotent (s : State) : step (step s .sweep) .sweep = step s .sweep := by
  cases h : due s <;> simp [step, h] <;> split <;> rfl

theorem wins_iff (s : State) (e : Event) :
    wins s e = true ↔ s.phase = .unopened ∧ ∃ src, e = .openOnce src := by
  cases e <;> cases h : s.phase <;> simp [wins, step, h] <;> split <;> simp_all

theorem open_erases (s : State) (src : Source) (ready : s.phase = .unopened) :
    let after := step s (.openOnce src)
    after.phase = .consumed ∧ attached after = false ∧ permits (db after) 0 0 = false := by
  simp [step, ready, attached, permits, live, db]

theorem no_rearm (s : State) (e : Event) (spent : s.phase ≠ .unopened) :
    (step s e).phase ≠ .unopened := by
  cases e <;> simp [step, spent] <;> split <;> simp [spent]

theorem spent_stays_spent (s : State) (es : List Event) (spent : s.phase ≠ .unopened) :
    successes s es = 0 := by
  induction es generalizing s with
  | nil => rfl
  | cons e es ih =>
    have no : wins s e ≠ true := fun ok => spent ((wins_iff s e).mp ok).1
    simp [successes, no, ih _ (no_rearm s e spent)]

theorem at_most_once (s : State) (es : List Event) : successes s es ≤ 1 := by
  induction es generalizing s with
  | nil => exact Nat.zero_le _
  | cons e es ih =>
    cases h : wins s e with
    | false => simpa [successes, h] using ih (step s e)
    | true =>
      have spent : (step s e).phase ≠ .unopened := by
        have consumed := (Bool.and_eq_true_iff.mp h).2
        simp at consumed
        simp [consumed]
      simp [successes, h, spent_stays_spent _ _ spent]

theorem time_monotone (s : State) (es : List Event) :
    s.now ≤ (es.foldl step s).now := by
  induction es generalizing s with
  | nil => exact Nat.le_refl _
  | cons e es ih =>
    have h : s.now ≤ (step s e).now := by cases e <;> simp [step] <;> split <;> simp
    exact Nat.le_trans h (ih _)

theorem due_stays_due (s : State) (es : List Event) (expired : due s = true) :
    due (es.foldl step s) = true := by
  cases h : s.started with
  | none => simp [due, deadline, h] at expired
  | some t =>
    unfold due at *
    rw [no_extension s es t h]
    cases hd : deadline s with
    | none => simp [hd] at expired
    | some date =>
      simp [hd] at expired
      simp [Nat.le_trans expired (time_monotone s es)]

theorem detached_forever (s : State) (es : List Event) (gone : attached s = false) :
    attached (es.foldl step s) = false := by
  induction es generalizing s with
  | nil => exact gone
  | cons e es ih =>
    apply ih
    cases e <;> simp [step, attached] at gone ⊢ <;> first | exact gone | split <;> simp_all

/-- No later open, timer start, cleanup or restart can make the old row
authorize a file again, even if an independent message still needs it. -/
theorem revoked_forever (s : State) (es : List Event) (denied : permits (db s) 0 0 = false) :
    permits (db (es.foldl step s)) 0 0 = false := by
  apply Bool.eq_false_iff.mpr
  simp only [ne_eq, available_iff]
  cases h : attached s with
  | false => simp [detached_forever s es h]
  | true =>
    have expired : due s = true := by
      cases hd : due s with
      | true => rfl
      | false =>
        have := (available_iff s).mpr ⟨h, hd⟩
        exact denied.symm.trans this
    simp [due_stays_due s es expired]

/-- A pending ordinary media export rechecks the message-specific permission
after the panel closes. The view-once lightbox itself offers no export. -/
theorem delayed_export_refused (s : State) (es : List Event)
    (denied : permits (db s) 0 0 = false) (session : Media.S) :
    let updated := { session with d := db (es.foldl step s), save := some (0, 0) }
    (Media.step updated .confirmSave).out = session.out := by
  simp [Media.step, stepCore, revoked_forever s es denied]

/-- When a previously unopened row is consumed first, exactly one transaction
erases it, whatever the order of local and linked-device actions that follow. -/
theorem first_open_wins (s : State) (src : Source) (es : List Event) (ready : s.phase = .unopened) :
    successes s (.openOnce src :: es) = 1 ∧
      permits (db (es.foldl step (step s (.openOnce src)))) 0 0 = false := by
  obtain ⟨consumed, _, denied⟩ := open_erases s src ready
  have winner := (wins_iff s (.openOnce src)).mpr ⟨ready, src, rfl⟩
  have spent : (step s (.openOnce src)).phase ≠ .unopened := by simp [consumed]
  exact ⟨by simp [successes, winner, spent_stays_spent _ _ spent], revoked_forever _ es denied⟩

end Media.Lifetime
