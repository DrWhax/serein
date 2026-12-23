import Queue
import Lean

/-! Run by Tools/verify-queue.sh; compared with `audit-expected.txt`. -/

open Queue

#print S
#print Phase
#print start
#print stop
#print stopAndWait
#print loopEnds
#print loopStep
#print step
#print Reach
#print Inv
#print shutdownClean
#print noRestartWhileDraining
#print oneAtATime
#print measure
#print Ev.isDrain
#print Lifecycle.Draining
#print Lifecycle.finish
#print Lifecycle.Store
#print Lifecycle.clear
#print Lifecycle.resume
#print Lifecycle.relink
#print Lifecycle.handoff
#print Lifecycle.phaseOK
#print Lifecycle.Only


open Lean Elab Command in
/-- Every constant of the Queue modules that the statements of `roots` use, following
types and definition bodies (theorems' proofs are not followed), sorted, with hashes. -/
elab "#audit_closure " roots:ident* : command => do
  let env ← getEnv
  let ours (c : Name) : Bool :=
    match env.getModuleIdxFor? c with
    | some i => (env.header.moduleNames[i.toNat]!).getRoot == `Queue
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

#audit_closure Drain.still_waiting Drain.both_return Drain.persistence Drain.observation Inv.reach shutdownClean_holds noRestartWhileDraining_holds oneAtATime_holds drain_can_terminate
  Lifecycle.relink_independent
  Lifecycle.begin_drain Lifecycle.drain_preserves Lifecycle.drain_run Lifecycle.finish_quiet Lifecycle.finish_possible Lifecycle.shutdown_keeps_pending Lifecycle.unlink_cuts_over Lifecycle.different_account_refused Lifecycle.same_account_relinks Lifecycle.Only.run Lifecycle.fresh_work_after_relink

#check @Drain.still_waiting
#check @Drain.both_return
#check @Drain.persistence
#check @Inv.reach
#check @shutdownClean_holds
#check @noRestartWhileDraining_holds
#check @oneAtATime_holds
#check @drain_can_terminate
#check @Lifecycle.relink_independent
#check @Lifecycle.begin_drain
#check @Lifecycle.drain_preserves
#check @Lifecycle.drain_run
#check @Lifecycle.finish_quiet
#check @Lifecycle.finish_possible
#check @Lifecycle.shutdown_keeps_pending
#check @Lifecycle.unlink_cuts_over
#check @Lifecycle.different_account_refused
#check @Lifecycle.same_account_relinks
#check @Lifecycle.Only.run
#check @Lifecycle.fresh_work_after_relink

open Lean Elab Command in
/-- `collectAxioms` for each theorem, on one line each. -/
elab "#audit_axioms " roots:ident* : command => do
  for r in roots do
    let n ← liftCoreM <| realizeGlobalConstNoOverloadWithInfo r
    let axs ← liftCoreM <| collectAxioms n
    let axs := axs.qsort (fun a b => a.toString < b.toString)
    logInfo m!"{n} depends on axioms: [{", ".intercalate (axs.toList.map toString)}]"

#audit_axioms Drain.still_waiting Drain.both_return Drain.persistence Inv.reach shutdownClean_holds noRestartWhileDraining_holds oneAtATime_holds drain_can_terminate
  Lifecycle.relink_independent
  Lifecycle.begin_drain Lifecycle.drain_preserves Lifecycle.drain_run Lifecycle.finish_quiet Lifecycle.finish_possible Lifecycle.shutdown_keeps_pending Lifecycle.unlink_cuts_over Lifecycle.different_account_refused Lifecycle.same_account_relinks Lifecycle.Only.run Lifecycle.fresh_work_after_relink
