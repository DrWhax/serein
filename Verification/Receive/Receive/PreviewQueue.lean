import Receive.Preview

/-!
The macOS one-item debounce queue at MainActor method boundaries. A flush
uses the mode saved with the pending notification. The schedule determines when
flush is called and supplies the focus and permission checks at that moment.
-/
namespace Receive.Preview

structure Item where
  mode : Mode
  pending : Pending
  deriving DecidableEq, Repr

inductive Event
  | add (item : Item)
  | clear
  | flush (focused enabled : Bool)
  deriving DecidableEq, Repr

def advance (q : Option Item) : Event → Option Item × Option Display
  | .add item => (some item, none)
  | .clear => (none, none)
  | .flush focused enabled =>
    (none, if focused || !enabled then none
           else q.bind fun item => render item.mode false item.pending)

def trace (q : Option Item) : List Event → List (Option Display)
  | [] => []
  | e :: es =>
    let (next, posted) := advance q e
    posted :: trace next es

theorem newest_wins (q : Option Item) (x y : Item) (es : List Event) :
    trace q (.add x :: .add y :: es) = none :: none :: trace (some y) es := rfl

theorem clear_forgets (q : Option Item) (es : List Event) :
    trace q (.clear :: es) = none :: trace none es := rfl

theorem flush_consumes (q : Option Item) (focused enabled : Bool) :
    (advance q (.flush focused enabled)).1 = none := rfl

theorem skipped_flush (q : Option Item) (focused enabled : Bool)
    (skip : focused = true ∨ enabled = false) :
    advance q (.flush focused enabled) = (none, none) := by
  rcases skip with h | h <;> simp [advance, h]

/-- At each add the two streams have the same redacted mode and agree on
whatever names that mode may display. All other fields may vary independently. -/
inductive Related : Event → Event → Prop
  | add (m : Mode) (p q : Pending) (redacted : m ≠ .message) (same : agrees m p q) :
      Related (.add ⟨m, p⟩) (.add ⟨m, q⟩)
  | clear : Related .clear .clear
  | flush (focused enabled : Bool) : Related (.flush focused enabled) (.flush focused enabled)

inductive Paired : List Event → List Event → Prop
  | nil : Paired [] []
  | cons {x y xs ys} : Related x y → Paired xs ys → Paired (x :: xs) (y :: ys)

def queuedText (q : Option Item) : Option Display :=
  q.bind fun item => render item.mode false item.pending

theorem step_equal {x y : Event} (pair : Related x y) (a b : Option Item)
    (same : queuedText a = queuedText b) :
    (advance a x).2 = (advance b y).2 ∧
    queuedText (advance a x).1 = queuedText (advance b y).1 := by
  cases pair with
  | add m p q hide agree =>
    have redacted : ∀ v, hidden m false v = true := by simp [hidden, hide]
    exact ⟨rfl, noninterference m false false p q (redacted p) (redacted q) agree⟩
  | clear => exact ⟨rfl, rfl⟩
  | flush focused enabled =>
    unfold queuedText at same
    simp [advance, same]

/-- This includes the positions of suppressed flushes, not only the strings
left after discarding omissions. Timing and the public schedule are fixed. -/
theorem trace_equal {xs ys : List Event} (pairs : Paired xs ys)
    (a b : Option Item) (same : queuedText a = queuedText b) :
    trace a xs = trace b ys := by
  induction pairs generalizing a b with
  | nil => rfl
  | cons pair _ ih =>
    obtain ⟨posted, held⟩ := step_equal pair a b same
    simp only [trace, posted, ih _ _ held]

end Receive.Preview
