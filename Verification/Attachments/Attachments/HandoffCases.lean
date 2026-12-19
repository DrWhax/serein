import Attachments.Drain

namespace Attachments.Handoff

private def initial : Slot :=
  ⟨⟨0, 0, true, [], [0], []⟩, 0, some ⟨false, none⟩, 1, 0, true, none, some 0, 1⟩

private def original : Ticket := ⟨0, 0, 0⟩

private def retry (s : Slot) : Slot :=
  match s.lease with
  | none => s
  | some id => complete s ⟨id, s.version, 1⟩

private def observe (s : Slot) : String :=
  let lease := match s.lease with
    | none => "-"
    | some 0 => "old"
    | some _ => "new"
  let path := s.path.map toString |>.getD "-"
  let visible (p : Nat) := if Media.permits s.media s.message p then "1" else "0"
  s!"{lease},{if s.pending then 1 else 0},{path},{visible 0}{visible 1}"

/-- Observe after the delayed writer, after any remaining job completes, and
after repeating the original completion. Source changes retain the signature. -/
def scenario (fields : List String) : Option String := do
  let [mode, change] := fields | none
  let s := if mode == "kept" then complete initial original else initial
  let s ← match change with
    | "live" | "cancel" => some s
    | "source" => some (step s (.source 1))
    | "erase" => some (step s (.revoke (some ⟨true, none⟩)))
    | "expire" => some (step s (.revoke (some ⟨false, some 1⟩)))
    | _ => none
  let s ← match mode with
    | "current" => some s
    | "requeue" => some (issue s)
    | "unlink" => some (unlink s)
    | "relink" | "kept" => some (relink (unlink s) 0)
    | "residue" => some (relink (issue (unlink s)) 0)
    | "oldFirst" | "newFirst" => some (issue (relink (unlink s) 0))
    | _ => none
  let s := if change == "cancel" then step s .cancel else s
  let s := if mode == "newFirst" then retry s else s
  let old := complete s original
  let next := retry old
  return s!"{observe old} / {observe next} / {observe (complete next original)}"

example : scenario ["current", "live"] = some "-,0,0,10 / -,0,0,10 / -,0,0,10" := by decide
example : scenario ["oldFirst", "live"] = some "new,1,-,00 / -,0,1,01 / -,0,1,01" := by decide
example : scenario ["newFirst", "live"] = some "-,0,1,01 / -,0,1,01 / -,0,1,01" := by decide
example : scenario ["unlink", "live"] = some "-,1,-,00 / -,1,-,00 / -,1,-,00" := by decide
example : scenario ["kept", "expire"] = some "-,0,0,00 / -,0,0,00 / -,0,0,00" := by decide
example : quiet (retire ⟨false, false, [1, 2]⟩ (.task 1)) = false := by decide
example : quiet (retire ⟨true, false, [1]⟩ (.task 1)) = false := by decide
example : quiet (retire ⟨false, true, [1]⟩ (.task 1)) = false := by decide
example : quiet (retire ⟨false, false, [2]⟩ (.task 2)) = true := by decide

end Attachments.Handoff
