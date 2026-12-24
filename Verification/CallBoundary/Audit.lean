import CallBoundary
import Lean

/-! Run by Tools/verify-callboundary.sh; compared with `audit-expected.txt`. -/

open CallBoundary

#print St
#print Cmd
#print CallR
#print GroupR
#print Out
#print Ev
#print Origin
#print St.init
#print selfId
#print send
#print send.sendLive
#print run
#print lookup
#print findGroup
#print findHeld
#print insertGroup
#print updGroup
#print live
#print maySignal
#print mayMessage
#print mayGroupMessage
#print report
#print step
#print St.ran
#print St.fresh
#print Allowed
#print CallBoundary.Inv
#print Core
#print Gens
#print Configured

open Lean Elab Command in
/-- Every constant of the CallBoundary modules that the statements of `roots` use, following
types and definition bodies (theorems' proofs are not followed), sorted, with hashes. -/
elab "#audit_closure " roots:ident* : command => do
  let env ← getEnv
  let ours (c : Name) : Bool :=
    match env.getModuleIdxFor? c with
    | some i => (env.header.moduleNames[i.toNat]!).getRoot == `CallBoundary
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

#audit_closure Origin.routed Origin.reused_number Origin.single_use Origin.current_room Origin.fresh Origin.exhausted Origin.chain Origin.observation Poll.once Poll.other_room Poll.disjoint Poll.limit Poll.accepted Poll.observation Confirmation.departed Confirmation.changed_device Confirmation.present_if_accurate Confirmation.observation send_cases send_none_cases stale_refused inv_init inv_step inv_reach gens_report step_out reported_only_refused Admission.exact_group Admission.fallback Admission.pending Admission.outside_roster Admission.older_ignored Admission.replacement Admission.failed_verification Admission.expiry Admission.removal Admission.no_revival Admission.leave_clears Admission.incremental Admission.update_origin Admission.step_origin Admission.history Admission.grouped_origin Admission.Lobby.request_alone Admission.Lobby.approval_required Admission.Lobby.issued_to_joined Admission.Lobby.withdrawal Admission.Lobby.blocked_stays_out Roster.confirmed_devices Roster.pending_irrelevant Roster.both_routes Roster.stale_denied Roster.profile_iff Roster.server_cannot_grant_profile Roster.exact_device_sets Session.disclosure_requires_both Session.signal_required Session.key_exact Session.superseded Session.conflict Session.silence Session.local_consent Session.addition_advances Session.departure Session.before_due Session.overlapping Session.old_replies Session.reconnect Session.receiver_revoked Session.receiver_stays_revoked
#check @Origin.routed
#check @Origin.reused_number
#check @Origin.single_use
#check @Origin.current_room
#check @Origin.fresh
#check @Origin.exhausted
#check @Origin.chain
#check @Poll.once
#check @Poll.other_room
#check @Poll.disjoint
#check @Poll.limit
#check @Poll.accepted
#check @Confirmation.departed
#check @Confirmation.changed_device
#check @Confirmation.present_if_accurate
#check @Session.old_replies
#check @Session.reconnect
#check @Session.receiver_revoked
#check @Session.receiver_stays_revoked
#check @Roster.exact_device_sets
#check @Session.disclosure_requires_both
#check @Session.signal_required
#check @Session.key_exact
#check @Session.superseded
#check @Session.conflict
#check @Session.silence
#check @Session.local_consent
#check @Session.addition_advances
#check @Session.departure
#check @Session.before_due
#check @Session.overlapping
#check @Roster.confirmed_devices
#check @Roster.pending_irrelevant
#check @Roster.both_routes
#check @Roster.stale_denied
#check @Roster.profile_iff
#check @Roster.server_cannot_grant_profile
#check @Admission.Lobby.request_alone
#check @Admission.Lobby.approval_required
#check @Admission.Lobby.issued_to_joined
#check @Admission.Lobby.withdrawal
#check @Admission.Lobby.blocked_stays_out
#check @Admission.exact_group
#check @Admission.fallback
#check @Admission.pending
#check @Admission.outside_roster
#check @Admission.older_ignored
#check @Admission.replacement
#check @Admission.failed_verification
#check @Admission.expiry
#check @Admission.removal
#check @Admission.no_revival
#check @Admission.leave_clears
#check @Admission.incremental
#check @Admission.update_origin
#check @Admission.step_origin
#check @Admission.history
#check @Admission.grouped_origin

#check @send_cases
#check @send_none_cases
#check @stale_refused
#check @inv_init
#check @inv_step
#check @inv_reach
#check @gens_report
#check @step_out
#check @reported_only_refused

open Lean Elab Command in
/-- `collectAxioms` for each theorem, on one line each. -/
elab "#audit_axioms " roots:ident* : command => do
  for r in roots do
    let n ← liftCoreM <| realizeGlobalConstNoOverloadWithInfo r
    let axs ← liftCoreM <| collectAxioms n
    let axs := axs.qsort (fun a b => a.toString < b.toString)
    logInfo m!"{n} depends on axioms: [{", ".intercalate (axs.toList.map toString)}]"

#audit_axioms Origin.routed Origin.reused_number Origin.single_use Origin.current_room Origin.fresh Origin.exhausted Origin.chain Poll.once Poll.other_room Poll.disjoint Poll.limit Poll.accepted Confirmation.departed Confirmation.changed_device Confirmation.present_if_accurate send_cases send_none_cases stale_refused inv_init inv_step inv_reach gens_report step_out reported_only_refused Admission.exact_group Admission.fallback Admission.pending Admission.outside_roster Admission.older_ignored Admission.replacement Admission.failed_verification Admission.expiry Admission.removal Admission.no_revival Admission.leave_clears Admission.incremental Admission.update_origin Admission.step_origin Admission.history Admission.grouped_origin Admission.Lobby.request_alone Admission.Lobby.approval_required Admission.Lobby.issued_to_joined Admission.Lobby.withdrawal Admission.Lobby.blocked_stays_out Roster.confirmed_devices Roster.pending_irrelevant Roster.both_routes Roster.stale_denied Roster.profile_iff Roster.server_cannot_grant_profile Roster.exact_device_sets Session.disclosure_requires_both Session.signal_required Session.key_exact Session.superseded Session.conflict Session.silence Session.local_consent Session.addition_advances Session.departure Session.before_due Session.overlapping Session.old_replies Session.reconnect Session.receiver_revoked Session.receiver_stays_revoked
