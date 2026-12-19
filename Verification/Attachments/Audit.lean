import Attachments
import Lean

/-! Run by Tools/verify-attachments.sh; compared with `audit-expected.txt`. -/

open Attachments

#print Blob
#print Integrity
#print Inc
#print Err
#print shapeOK
#print decrypt
#print ciphertextSize
#print margin
#print Att
#print File
#print Resp
#print S
#print describe
#print setAtt
#print download
#print consume
#print step
#print Reach
#print Delivered
#print Published
#print Fetched
#print Attachments.Inv
#print Handoff.Slot
#print Handoff.Ticket
#print Handoff.Slot.media
#print Handoff.accepts
#print Handoff.complete
#print Handoff.step
#print Handoff.Fresh
#print Handoff.retire
#print Handoff.quiet
#print Handoff.cutover


open Lean Elab Command in
/-- Every constant of Attachments, Media and Queue that the statements of `roots` use, following
types and definition bodies (theorems' proofs are not followed), sorted, with hashes. -/
elab "#audit_closure " roots:ident* : command => do
  let env ← getEnv
  let ours (c : Name) : Bool :=
    match env.getModuleIdxFor? c with
    | some i => [`Attachments, `Media, `Queue].contains (env.header.moduleNames[i.toNat]!).getRoot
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

#audit_closure decrypt_ok describe_ok delivered_holds published_holds fetched_holds Publication.publish_current
  Budget.bounded Budget.progress Budget.no_overbooking
  Handoff.revoked_hidden Handoff.old_inert_after_requeue
  Handoff.accepts_iff Handoff.stale_unchanged Handoff.accepted_visible Handoff.changed_source_requeued Handoff.unlink_preserves_media Handoff.relink_preserves_media Handoff.other_account_refused Handoff.Fresh.step Handoff.Fresh.run Handoff.old_inert_after_unlink Handoff.old_inert_after_relink Handoff.completed_inert Handoff.tracked_iff Handoff.quiet_iff Handoff.can_drain Handoff.cutover_safe

#check @decrypt_ok
#check @describe_ok
#check @delivered_holds
#check @published_holds
#check @fetched_holds

open Lean Elab Command in
/-- `collectAxioms` for each theorem, on one line each. -/
elab "#audit_axioms " roots:ident* : command => do
  for r in roots do
    let n ← liftCoreM <| realizeGlobalConstNoOverloadWithInfo r
    let axs ← liftCoreM <| collectAxioms n
    let axs := axs.qsort (fun a b => a.toString < b.toString)
    logInfo m!"{n} depends on axioms: [{", ".intercalate (axs.toList.map toString)}]"

#audit_axioms decrypt_ok describe_ok delivered_holds published_holds fetched_holds Publication.publish_current
  Budget.bounded Budget.progress Budget.no_overbooking
  Handoff.revoked_hidden Handoff.old_inert_after_requeue
  Handoff.accepts_iff Handoff.stale_unchanged Handoff.accepted_visible Handoff.changed_source_requeued Handoff.unlink_preserves_media Handoff.relink_preserves_media Handoff.other_account_refused Handoff.Fresh.step Handoff.Fresh.run Handoff.old_inert_after_unlink Handoff.old_inert_after_relink Handoff.completed_inert Handoff.tracked_iff Handoff.quiet_iff Handoff.can_drain Handoff.cutover_safe
#check @Publication.publish_current
#check @Budget.bounded
#check @Budget.progress
#check @Budget.no_overbooking
#check @Handoff.revoked_hidden
#check @Handoff.old_inert_after_requeue
#check @Handoff.accepts_iff
#check @Handoff.stale_unchanged
#check @Handoff.accepted_visible
#check @Handoff.changed_source_requeued
#check @Handoff.unlink_preserves_media
#check @Handoff.relink_preserves_media
#check @Handoff.other_account_refused
#check @Handoff.Fresh.step
#check @Handoff.Fresh.run
#check @Handoff.old_inert_after_unlink
#check @Handoff.old_inert_after_relink
#check @Handoff.completed_inert
#check @Handoff.tracked_iff
#check @Handoff.quiet_iff
#check @Handoff.can_drain
#check @Handoff.cutover_safe
