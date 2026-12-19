import Media.Lifetime
import Media.Trace

/-! Storage observations after each event in the Swift conformance rig. -/
namespace Media.Lifetime

private def parseEvent (word : String) : Option Event :=
  match word with
  | "read" => some .startTimer
  | "local" => some (.openOnce .local)
  | "sync" => some (.openOnce .linked)
  | "sweep" => some .sweep
  | "delete" => some .delete
  | "restart" => some .restart
  | _ => if word.startsWith "+" then (word.drop 1).toString.toNat?.map Event.advance else none

private def phaseCode : Phase → String
  | .ordinary => "ordinary"
  | .unopened => "unopened"
  | .consumed => "consumed"
  | .deleted => "deleted"

private def observation (s : State) (won : Bool) : String :=
  let column (value : Option Nat) :=
    if s.phase == .deleted then "-" else (value.map toString).getD "-"
  let d := db s
  let flags := [won, attached s, permits d 0 0, permits d 1 0, permitsAny d 0]
  s!"{phaseCode s.phase}:{column s.started}:{column (deadline s)}:{String.join (flags.map b01)}"

def answer (line : String) : Option String := do
  let [initial, schedule] := line.splitOn " | " | none
  let [kind, duration, shared] := initial.splitOn " " | none
  let phase ← match kind with
    | "ordinary" => some Phase.ordinary
    | "once" => some Phase.unopened
    | _ => none
  let sharing ← match shared with
    | "1" => some true
    | "0" => some false
    | _ => none
  let start : State := ⟨phase, ← duration.toNat?, none, 1000, sharing⟩
  let events ← (schedule.splitOn " ").mapM parseEvent
  let mut out := [observation start false]
  let mut s := start
  for e in events do
    let won := wins s e
    s := step s e
    out := observation s won :: out
  return " ".intercalate out.reverse

private def fresh : State := ⟨.unopened, 2, none, 1000, true⟩
private def before := [Event.startTimer, .advance 1999, .startTimer].foldl step fresh
private def boundary := step before (.advance 1)
private def opened := step fresh (.openOnce .linked)

example : deadline before = some 3000 := by decide
example : permits (db before) 0 0 = true := by decide
example : step before .sweep = before := by decide
example : boundary.phase = .unopened ∧ permits (db boundary) 0 0 = false := by decide
example : (step boundary .sweep).phase = .deleted := by decide
example : permits (db opened) 0 0 = false ∧ permitsAny (db opened) 0 = true := by decide
example : successes fresh [.openOnce .linked, .restart, .openOnce .local] = 1 := by decide
example : successes fresh [.openOnce .local, .openOnce .linked, .openOnce .local] = 1 := by decide
example : successes { fresh with phase := .ordinary } [.openOnce .local, .openOnce .linked] = 0 := by decide
example : successes fresh [.delete, .openOnce .local] = 0 := by decide

end Media.Lifetime
