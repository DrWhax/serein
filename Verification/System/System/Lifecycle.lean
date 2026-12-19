import Receive.Effects
import Receive.Trace
import Attachments.Handoff
import System.Trace

namespace SereinSystem.Lifecycle
open Attachments.Handoff

/-- An incoming ordinary message with one document and a two-second timer.
The concrete fixture sets its timer inside the receive transaction. -/
structure State where
  file : Slot
  permitted : Bool

def start (i : Receive.Effects.Input) (d : Receive.Done) : State :=
  let o := Receive.Effects.project i d
  let pending := o.any fun r => r.downloads.contains .document
  let row : Option Media.Row := if o.isSome then some ⟨false, some 3000⟩ else none
  let slot : Slot := ⟨sample.account, 0, row, 1000, 0, pending, none, none, 1⟩
  ⟨if pending then issue slot else slot, o.any (·.notify)⟩

def eligible (s : State) := s.permitted && Media.live s.file.media 0
def display (s : State) := Media.permits s.file.media 0 0
def erase (s : State) : State :=
  ⟨{ s.file with row := none, path := none, lease := none, pending := false }, false⟩

inductive Event | publish | mute | advance | deadline | sweep | remove | reopen
  deriving Repr

def step (s : State) : Event → State
  | .publish => { s with file := complete s.file ⟨1,0,0⟩ }
  | .mute => { s with permitted := false }
  | .advance => { s with file.now := s.file.now + 1999 }
  | .deadline => { s with file.now := s.file.now + 1 }
  | .sweep => if Media.live s.file.media 0 then s else erase s
  | .remove => erase s
  | .reopen => s

def revoked (s : State) : Prop :=
  s.file.row = none ∧ s.file.lease = none ∧ s.file.path = none ∧ s.permitted = false

theorem rejected (i : Receive.Effects.Input) (d : Receive.Done)
    (no : d.verdict.accepted = false) : revoked (start i d) := by
  simp [revoked, start, Receive.Effects.rejected_silent i d no]

theorem erased (s : State) : revoked (erase s) := by simp [revoked, erase]

theorem closed (s : State) (h : revoked s) (es : List Event) :
    revoked (es.foldl step s) := by
  induction es generalizing s with
  | nil => exact h
  | cons e _ ih =>
    apply ih
    obtain ⟨r,l,p,n⟩ := h
    cases e <;> simp [step, revoked, complete, erase, r, l, p, n] <;> split <;> simp [r, l, p, n]

theorem withdrawn (s : State) (h : revoked s) : eligible s = false ∧ display s = false := by
  simp [eligible, display, Media.permits, Media.live, Slot.media, h.1, h.2.2.2]

theorem no_late_effects (s : State) (es : List Event) :
    let t := es.foldl step (erase s)
    eligible t = false ∧ display t = false ∧ t.file.lease = none := by
  have h := closed _ (erased s) es
  exact ⟨(withdrawn _ h).1, (withdrawn _ h).2, h.2.1⟩

theorem expired (s : State) (msg : s.file.message = 0)
    (r : s.file.row = some ⟨false, some 3000⟩) (time : 3000 ≤ s.file.now) :
    eligible s = false ∧ display s = false ∧ revoked (step s .sweep) := by
  have off : Media.live s.file.media 0 = false := by
    simp [Media.live, Slot.media, msg, r, Nat.not_lt_of_ge time]
  simp [eligible, display, Media.permits, off, step, erased]

def obs (s : State) : String :=
  let bit := fun b : Bool => if b then "1" else "0"
  bit s.file.row.isSome ++ bit (eligible s) ++ bit s.file.lease.isSome ++
    bit s.file.path.isSome ++ bit (display s)

def code : Event → String
  | .publish => "publish" | .mute => "mute" | .advance => "advance"
  | .deadline => "deadline" | .sweep => "sweep" | .remove => "remove" | .reopen => "reopen"

def schedule (i : Nat) : List Event :=
  (if i.testBit 0 then [.publish] else []) ++
  (if i.testBit 1 then [.mute] else []) ++
  (if i.testBit 2 then [.remove] else []) ++ [.reopen, .publish, .advance] ++
  (if i.testBit 3 then [.remove] else []) ++ [.deadline, .sweep, .publish, .reopen]

def scenario (line : String) : Option String := do
  let [perms, msg, mask] := line.splitOn " | " | none
  let p ← Receive.parsePerms (Receive.words perms)
  let m ← Receive.parseMsg (Receive.words msg)
  let n ← mask.toNat?
  let input : Receive.Effects.Input := ⟨[.document], false, !n.testBit 4, false⟩
  let mut s := start input ⟨m, p, false, Receive.judge p m false⟩
  let mut out := ["receive=" ++ obs s]
  for event in schedule n do
    s := step s event
    out := (code event ++ "=" ++ obs s) :: out
  return " ".intercalate out.reverse

end SereinSystem.Lifecycle
