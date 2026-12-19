import Receive
import Lean

/-! Run by Tools/verify-receive.sh; compared with `audit-expected.txt`. -/

open Receive

#print Kind
#print Msg
#print Grp
#print Perms
#print isBlocked
#print mayPost
#print isAccepted
#print Verdict
#print intoGroup
#print judge
#print Env
#print Done
#print S
#print judged
#print step
#print run
#print Reach
#print postable
#print authorized
#print allowed
#print judgedNow
#print notOnOldGroup
#print endsOnce
#print Ended
#print keeps
#print Keeps
#print shut
#print ids
#print Once
#print Effects.Input
#print Effects.Output
#print Effects.ordinary
#print Effects.project
#print Effects.outputs
#print Effects.delta


open Lean Elab Command in
/-- Every constant of the Receive modules that the statements of `roots` use, following
types and definition bodies (theorems' proofs are not followed), sorted, with hashes. -/
elab "#audit_closure " roots:ident* : command => do
  let env ← getEnv
  let ours (c : Name) : Bool :=
    match env.getModuleIdxFor? c with
    | some i => (env.header.moduleNames[i.toNat]!).getRoot == `Receive
    | none => false
  let mut todo : Array Name := #[]
  for r in roots do
    let n ← liftCoreM <| realizeGlobalConstNoOverloadWithInfo r
    let some ci := env.find? n | throwError "unknown {n}"
    todo := todo ++ ci.type.getUsedConstants
  let mut seen : NameSet := {}
  while h : todo.size > 0 do
    let c := todo[todo.size - 1]
    todo := todo.pop
    if seen.contains c || !ours c then continue
    seen := seen.insert c
    let some ci := env.find? c | continue
    todo := todo ++ ci.type.getUsedConstants
    match ci with
    | .defnInfo v => todo := todo ++ v.value.getUsedConstants
    | .inductInfo v => todo := todo ++ v.ctors.toArray
    | .ctorInfo v => todo := todo.push v.induct
    | _ => pure ()
  let names := seen.toArray.qsort (fun a b => a.toString < b.toString)
  logInfo m!"{names.size} definitions"
  for c in names do
    let some ci := env.find? c | continue
    let v := match ci with
      | .defnInfo v => toString v.value.hash
      | .inductInfo v => toString (hash (v.ctors.map toString))
      | _ => "-"
    logInfo m!"{c} {ci.type.hash} {v}"

#audit_closure judge_authorized judge_current step_done ended_authorized ended_current waiting_holds run_done blocked_stays_out shut_stays_out reach_once ended_not_again
  Effects.rejected_silent Effects.project_iff Effects.network_effects Effects.request_private Effects.muted_silent Effects.step_origin Effects.ledger_step Effects.unique_effects Effects.effect_authorized Effects.waiting_silent Effects.rejected_step Effects.never_again Effects.blocked_run Effects.closed_group_run

#check @judge_authorized
#check @judge_current
#check @step_done
#check @ended_authorized
#check @ended_current
#check @waiting_holds
#check @run_done
#check @blocked_stays_out
#check @shut_stays_out
#check @reach_once
#check @ended_not_again
#check @Effects.rejected_silent
#check @Effects.project_iff
#check @Effects.network_effects
#check @Effects.request_private
#check @Effects.muted_silent
#check @Effects.step_origin
#check @Effects.ledger_step
#check @Effects.unique_effects
#check @Effects.effect_authorized
#check @Effects.waiting_silent
#check @Effects.rejected_step
#check @Effects.never_again
#check @Effects.blocked_run
#check @Effects.closed_group_run

open Lean Elab Command in
/-- `collectAxioms` for each theorem, on one line each. -/
elab "#audit_axioms " roots:ident* : command => do
  for r in roots do
    let n ← liftCoreM <| realizeGlobalConstNoOverloadWithInfo r
    let axs ← liftCoreM <| collectAxioms n
    let axs := axs.qsort (fun a b => a.toString < b.toString)
    logInfo m!"{n} depends on axioms: [{", ".intercalate (axs.toList.map toString)}]"

#audit_axioms judge_authorized judge_current step_done ended_authorized ended_current waiting_holds run_done blocked_stays_out shut_stays_out reach_once ended_not_again
  Effects.rejected_silent Effects.project_iff Effects.network_effects Effects.request_private Effects.muted_silent Effects.step_origin Effects.ledger_step Effects.unique_effects Effects.effect_authorized Effects.waiting_silent Effects.rejected_step Effects.never_again Effects.blocked_run Effects.closed_group_run
