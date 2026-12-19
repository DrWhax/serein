import Receive.Props

/-! # Successful behaviour, checked by the kernel

The safety theorems alone would accept a receiver that lets nothing in. These are finite runs in
which things must happen (`Tools/verify-model-progress.py` breaks `candidate` in three ways and
requires them to fail). -/

namespace Receive.Nonvacuity

def candidate (s : S) (e : Ev) : S := step s e

private def grp (rev : Nat) (members : List Nat) : Grp := ⟨rev, members, [0], false, false⟩
private def p0 : Perms := ⟨[], [], [], false, [1], [], [(10, grp 1 [0, 1])]⟩
private def text (src : Nat) (g : Option (Nat × Nat)) : Msg := ⟨0, src, true, true, false, .message, g, false, false, false⟩
private def verdicts (s : S) : List (Nat × Verdict) := s.done.map fun d => (d.msg.id, d.verdict)

private def s1 : S := step (S.init p0) (.arrive (text 1 none))
/-- A contact's message is let in, with a receipt. -/
example : verdicts (candidate s1 (.process 0)) = [(0, .accept (.direct 1) true)] := by decide

private def s2 : S := step (S.init p0) (.arrive (text 1 (some (10, 1))))
/-- A member's message is let into the group (whose request is open: no receipt). -/
example : verdicts (candidate s2 (.process 0)) = [(0, .accept (.group 10) false)] := by decide

private def s3 : S := step (S.init p0) (.arrive (text 2 (some (10, 2))))
/-- A message from a revision we do not have waits for its group… -/
example : (candidate s3 (.process 0)).waiting = some (0, 10) ∧ (candidate s3 (.process 0)).queue.length = 1 := by decide
/-- …and the member added in that revision gets in once it is refreshed. -/
example : verdicts (candidate ([Ev.process 0, .refreshed (some (some (grp 2 [0, 1, 2])))].foldl step s3) (.process 0)) =
    [(0, .accept (.group 10) false)] := by decide

/-- While its refresh fails, another chat's message goes on. -/
private def s4 : S := [Ev.process 0, .refreshed none, .arrive (text 1 none)].foldl step s3
example : verdicts (candidate s4 (.process 1)) = [(1, .accept (.direct 1) true)] ∧ (candidate s4 (.process 1)).queue.length = 1 := by decide

end Receive.Nonvacuity
