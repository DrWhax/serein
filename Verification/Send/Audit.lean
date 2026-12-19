import Send
import Lean

/-! Run by Tools/verify-send.sh; compared with `audit-expected.txt`: the definitions the
properties are written in, every definition the theorem statements depend on (with hashes), the
statements, and each theorem's axioms (only `propext`, `Classical.choice`, `Quot.sound`). -/

open Send

#print Data
#print Content
#print Content.carries
#print Data.onlyDeletes
#print Content.onlyRetracts
#print Target
#print S
#print S.blocked
#print authorized
#print recipients
#print stepCore
#print submitted
#print submitAuthorized
#print contentNeedsSource
#print retractionGoes
#print groupRecipients
#print Submission.member
#print Submission.sameIdentity
#print Submission.retryValid
#print Submission.permits
#print Submission.Eligible
#print Submission.storedKey
#print Submission.trustedForSending
#print Fanout.Kind.content
#print Fanout.plan
#print Fanout.sourceOK
#print Fanout.keyOK
#print Fanout.multi
#print Fanout.individual
#print Fanout.Eligible
#print Fanout.submit
#print Fanout.distribute


open Lean Elab Command in
/-- Every constant of the four local models that the statements of `roots` use, following
types and definition bodies (theorems' proofs are not followed), sorted, with hashes. -/
elab "#audit_closure " roots:ident* : command => do
  let env ← getEnv
  let ours (c : Name) : Bool :=
    match env.getModuleIdxFor? c with
    | some i => [`Send, `Identity, `Group, `Resend].contains (env.header.moduleNames[i.toNat]!).getRoot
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

#audit_closure onlyRetracts_carries onlyRetracts_extra group_ignores_contacts direct_ignores_groups blocked_contact_refused blocked_group_refused retraction_ignores_messages content_needs_live recipients_mem step_out submitAuthorized_holds contentNeedsSource_holds retractionGoes_holds groupRecipients_holds
  Fanout.individual_agrees
  Submission.identity_iff Submission.member_iff Submission.permits_iff Submission.grant_for_encryption_key Submission.replaced_key_refused Submission.live_sources Submission.retry_provenance
  Submission.first_contact Submission.persisted_and_trusted Submission.submission_preserves_key
  Fanout.plan_inside Fanout.plan_outside Fanout.source_iff Fanout.multi_iff Fanout.individual_iff Fanout.holders_current Fanout.submission_authorized Fanout.rotation_retires Fanout.stale_refused Fanout.rotating_plan_refuses_old Fanout.outside_update_only Fanout.submission_output Fanout.emitted_authorized Fanout.submit_reachable Fanout.distribute_reachable Fanout.distribution_authorized

#check @onlyRetracts_carries
#check @onlyRetracts_extra
#check @group_ignores_contacts
#check @direct_ignores_groups
#check @blocked_contact_refused
#check @blocked_group_refused
#check @retraction_ignores_messages
#check @content_needs_live
#check @recipients_mem
#check @step_out
#check @submitAuthorized_holds
#check @contentNeedsSource_holds
#check @retractionGoes_holds
#check @groupRecipients_holds
#check @Submission.identity_iff
#check @Submission.member_iff
#check @Submission.permits_iff
#check @Submission.grant_for_encryption_key
#check @Submission.replaced_key_refused
#check @Submission.live_sources
#check @Submission.retry_provenance
#check @Submission.first_contact
#check @Submission.persisted_and_trusted
#check @Submission.submission_preserves_key
#check @Fanout.plan_inside
#check @Fanout.plan_outside
#check @Fanout.source_iff
#check @Fanout.multi_iff
#check @Fanout.individual_iff
#check @Fanout.individual_agrees
#check @Fanout.holders_current
#check @Fanout.submission_authorized
#check @Fanout.rotation_retires
#check @Fanout.stale_refused
#check @Fanout.rotating_plan_refuses_old
#check @Fanout.outside_update_only
#check @Fanout.submission_output
#check @Fanout.emitted_authorized
#check @Fanout.submit_reachable
#check @Fanout.distribute_reachable
#check @Fanout.distribution_authorized

open Lean Elab Command in
/-- `collectAxioms` for each theorem, on one line each. -/
elab "#audit_axioms " roots:ident* : command => do
  for r in roots do
    let n ← liftCoreM <| realizeGlobalConstNoOverloadWithInfo r
    let axs ← liftCoreM <| collectAxioms n
    let axs := axs.qsort (fun a b => a.toString < b.toString)
    logInfo m!"{n} depends on axioms: [{", ".intercalate (axs.toList.map toString)}]"

#audit_axioms onlyRetracts_carries onlyRetracts_extra group_ignores_contacts direct_ignores_groups blocked_contact_refused blocked_group_refused retraction_ignores_messages content_needs_live recipients_mem step_out submitAuthorized_holds contentNeedsSource_holds retractionGoes_holds groupRecipients_holds
  Fanout.individual_agrees
  Submission.identity_iff Submission.member_iff Submission.permits_iff Submission.grant_for_encryption_key Submission.replaced_key_refused Submission.live_sources Submission.retry_provenance
  Submission.first_contact Submission.persisted_and_trusted Submission.submission_preserves_key
  Fanout.plan_inside Fanout.plan_outside Fanout.source_iff Fanout.multi_iff Fanout.individual_iff Fanout.holders_current Fanout.submission_authorized Fanout.rotation_retires Fanout.stale_refused Fanout.rotating_plan_refuses_old Fanout.outside_update_only Fanout.submission_output Fanout.emitted_authorized Fanout.submit_reachable Fanout.distribute_reachable Fanout.distribution_authorized
