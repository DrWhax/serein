import Receive.Props

/-! # Adversarial interleavings, checked by the kernel

Permissions that change between an envelope's arrival and its end, and fabricated results that the
properties must reject (so that they say something). -/

namespace Receive.Regression

private def grp (rev : Nat) (members : List Nat) (announce terminated : Bool) : Grp := ⟨rev, members, [0], announce, terminated⟩
private def p0 : Perms := ⟨[], [], [], false, [1, 2], [], [(10, grp 1 [0, 1, 2] false false)]⟩
private def inGroup (rev : Nat) : Msg := ⟨0, 1, true, true, false, .message, some (10, rev), false, false, false⟩
private def direct : Msg := ⟨0, 1, true, true, false, .message, none, false, false, false⟩
private def go (m : Msg) (es : List Ev) : List Verdict := (run (S.init p0) (.arrive m :: es)).done.map (·.verdict)
private def with1 (g : Grp) : Perms := { p0 with groups := [(10, g)] }

/-- Cached, then blocked — by service id, by number, or the group — then processed. -/
example : go direct [.perms { p0 with blocked := [1] }, .process 0] = [.drop] := by decide
example : go direct [.perms { p0 with blockedNumbers := [1] }, .process 0] = [.drop] := by decide
example : go (inGroup 1) [.perms { p0 with blockedGroups := [10] }, .process 0] = [.drop] := by decide
/-- Blocked while the app was closed, or while the group was being refreshed. -/
example : go direct [.perms { p0 with blocked := [1] }, .restart, .process 0] = [.drop] := by decide
example : go (inGroup 2) [.process 0, .perms { p0 with blocked := [1] }, .refreshed (some (some (grp 2 [0, 1] false false))), .process 0] = [.drop] := by decide
/-- Removed, or no longer allowed to post, by the revision the message names. -/
example : go (inGroup 2) [.process 0, .refreshed (some (some (grp 2 [0, 2] false false))), .process 0] = [.drop] := by decide
example : go (inGroup 2) [.process 0, .refreshed (some (some (grp 2 [0, 1] true false))), .process 0] = [.drop] := by decide
example : go (inGroup 2) [.process 0, .refreshed (some (some (grp 2 [0, 1] false true))), .process 0] = [.drop] := by decide
/-- Removed and added again before it is processed: judged on what holds then. -/
example : go (inGroup 1) [.perms (with1 (grp 2 [0, 2] false false)), .perms (with1 (grp 3 [0, 1] false false)), .process 0] =
    [.accept (.group 10) false] := by decide

/-- A context without the group's key is not a way around the story checks. -/
example : judge p0 { direct with storyFlag := true, reply := true, keyless := true } false = .invalid := by decide

/-- The properties reject a message kept although its sender is blocked, one kept on the
permissions of its arrival, and an envelope lost. -/
private def blocked1 : S := step (step (S.init p0) (.arrive direct)) (.perms { p0 with blocked := [1] })
private def kept (p : Perms) : S := { blocked1 with queue := [], done := [⟨direct, p, false, .accept (.direct 1) true⟩] }
example : judgedNow blocked1 (.process 0) (kept blocked1.perms) = false := by decide
example : judgedNow blocked1 (.process 0) (kept p0) = false := by decide
example : endsOnce blocked1 (.process 0) { blocked1 with queue := [] } = false := by decide

end Receive.Regression
