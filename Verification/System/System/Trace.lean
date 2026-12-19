import System.Model

namespace SereinSystem

def sample : Disk :=
  ⟨⟨1, 0, true, [], [0], []⟩, ⟨.unopened, 2, some 1000, 1000, false⟩⟩

def parse (raw : String) : Option Event :=
  match raw.splitOn "." with
  | ["begin"] => some .begin
  | ["decode", t] => t.toNat?.map (.decoded · true)
  | ["fail", t] => t.toNat?.map (.decoded · false)
  | ["rollback", t] => t.toNat?.map (.write · .rollback)
  | ["before", t] => t.toNat?.map (.write · .crashBefore)
  | ["after", t] => t.toNat?.map (.write · .crashAfter)
  | ["commit", t] => t.toNat?.map (.write · .committed)
  | ["show", t] => t.toNat?.map .present
  | ["close"] => some .close
  | ["restart"] => some .restart
  | ["unlink"] => some .unlink
  | ["relink", a] => a.toNat?.map .relink
  | ["sync"] => some .syncOpen
  | ["delete"] => some .remove
  | ["advance", n] => n.toNat?.map .advance
  | _ => none

def bit (b : Bool) : String := if b then "1" else "0"

def observe (s : State) : String :=
  let m := s.disk.message
  let phase := match m.phase with
    | .unopened => "ready"
    | .ordinary => "ordinary"
    | .consumed => "spent"
    | .deleted => "gone"
  let flags := [s.disk.account.credentials, Media.Lifetime.attached m, Media.permits (Media.Lifetime.db m) 0 0]
  s!"{phase}.{String.join (flags.map bit)}"

def replay (line : String) : Option String := do
  let es ← (line.splitOn " ").mapM parse
  let mut s := initial sample
  let mut out := []
  for e in es do
    s := step s e
    out := observe s :: out
  return " ".intercalate out.reverse

/-- Final foreground state for the app's gated async tests. -/
def viewer (line : String) : Option String := do
  let es ← (line.splitOn " ").mapM parse
  let final := run (initial sample) es
  return s!"{bit (final.stage == .visible)} {final.shown}"

/-- Human-readable trace including viewer stage, request number and presentation count. -/
def inspectTrace (line : String) : Option String := do
  let es ← (line.splitOn " ").mapM parse
  let mut s := initial sample
  let mut out := []
  for e in es do
    s := step s e
    out := s!"{observe s}:{repr s.stage}:{s.token}:{s.shown}" :: out
  return " ".intercalate out.reverse

end SereinSystem
