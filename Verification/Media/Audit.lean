import Media
import Lean

/-! Run by Tools/verify-media.sh; compared with `audit-expected.txt`. -/

open Media

#print Row
#print Db
#print live
#print permits
#print permitsAny
#print avail
#print UI
#print apply
#print stepCore
#print handedOutPermitted
#print decodePermitted
#print updateRevokes
#print Lifetime.Phase
#print Lifetime.State
#print Lifetime.Event
#print Lifetime.deadline
#print Lifetime.due
#print Lifetime.attached
#print Lifetime.db
#print Lifetime.step
#print Lifetime.wins
#print Lifetime.successes
#print ViewOnceSend.prepare
#print ViewOnceSend.transcript
#print ViewOnceSend.retryable
#print ViewOnceSend.erased


open Lean Elab Command in
/-- Every constant of the Media modules that the statements of `roots` use, following
types and definition bodies (theorems' proofs are not followed), sorted, with hashes. -/
elab "#audit_closure " roots:ident* : command => do
  let env ← getEnv
  let ours (c : Name) : Bool :=
    match env.getModuleIdxFor? c with
    | some i => (env.header.moduleNames[i.toNat]!).getRoot == `Media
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

#audit_closure permits_other_ref deleted_permits_nothing erased_permits_nothing expired_permits_nothing avail_mem out_step handedOutPermitted_holds decodePermitted_holds updateRevokes_holds Playback.completion_authorized
  Lifetime.first_read Lifetime.disabled Lifetime.timer_fixed Lifetime.no_extension Lifetime.available_iff Lifetime.sharing Lifetime.deadline_revokes Lifetime.sweep_iff Lifetime.sweep_idempotent Lifetime.wins_iff Lifetime.open_erases Lifetime.no_rearm Lifetime.spent_stays_spent Lifetime.at_most_once Lifetime.time_monotone Lifetime.due_stays_due Lifetime.detached_forever Lifetime.revoked_forever Lifetime.delayed_export_refused Lifetime.first_open_wins
  ViewOnceSend.eligible_iff ViewOnceSend.draft_private ViewOnceSend.ordinary_unchanged ViewOnceSend.sent_projection ViewOnceSend.erase_iff ViewOnceSend.retry_keeps_copy ViewOnceSend.erase_final ViewOnceSend.no_restore

#check @permits_other_ref
#check @deleted_permits_nothing
#check @erased_permits_nothing
#check @expired_permits_nothing
#check @avail_mem
#check @out_step
#check @handedOutPermitted_holds
#check @decodePermitted_holds
#check @updateRevokes_holds

open Lean Elab Command in
/-- `collectAxioms` for each theorem, on one line each. -/
elab "#audit_axioms " roots:ident* : command => do
  for r in roots do
    let n ← liftCoreM <| realizeGlobalConstNoOverloadWithInfo r
    let axs ← liftCoreM <| collectAxioms n
    let axs := axs.qsort (fun a b => a.toString < b.toString)
    logInfo m!"{n} depends on axioms: [{", ".intercalate (axs.toList.map toString)}]"

#audit_axioms permits_other_ref deleted_permits_nothing erased_permits_nothing expired_permits_nothing avail_mem out_step handedOutPermitted_holds decodePermitted_holds updateRevokes_holds Playback.completion_authorized
  Lifetime.first_read Lifetime.disabled Lifetime.timer_fixed Lifetime.no_extension Lifetime.available_iff Lifetime.sharing Lifetime.deadline_revokes Lifetime.sweep_iff Lifetime.sweep_idempotent Lifetime.wins_iff Lifetime.open_erases Lifetime.no_rearm Lifetime.spent_stays_spent Lifetime.at_most_once Lifetime.time_monotone Lifetime.due_stays_due Lifetime.detached_forever Lifetime.revoked_forever Lifetime.delayed_export_refused Lifetime.first_open_wins
  ViewOnceSend.eligible_iff ViewOnceSend.draft_private ViewOnceSend.ordinary_unchanged ViewOnceSend.sent_projection ViewOnceSend.erase_iff ViewOnceSend.retry_keeps_copy ViewOnceSend.erase_final ViewOnceSend.no_restore
#check @Playback.completion_authorized
#check @Lifetime.first_read
#check @Lifetime.disabled
#check @Lifetime.timer_fixed
#check @Lifetime.no_extension
#check @Lifetime.available_iff
#check @Lifetime.sharing
#check @Lifetime.deadline_revokes
#check @Lifetime.sweep_iff
#check @Lifetime.sweep_idempotent
#check @Lifetime.wins_iff
#check @Lifetime.open_erases
#check @Lifetime.no_rearm
#check @Lifetime.spent_stays_spent
#check @Lifetime.at_most_once
#check @Lifetime.time_monotone
#check @Lifetime.due_stays_due
#check @Lifetime.detached_forever
#check @Lifetime.revoked_forever
#check @Lifetime.delayed_export_refused
#check @Lifetime.first_open_wins
#check @ViewOnceSend.eligible_iff
#check @ViewOnceSend.draft_private
#check @ViewOnceSend.ordinary_unchanged
#check @ViewOnceSend.sent_projection
#check @ViewOnceSend.erase_iff
#check @ViewOnceSend.retry_keeps_copy
#check @ViewOnceSend.erase_final
#check @ViewOnceSend.no_restore
