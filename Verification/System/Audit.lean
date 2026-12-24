import System
import Lean

open SereinSystem

#print Disk
#print Stage
#print State
#print Result
#print Event
#print initial
#print eligible
#print consumed
#print write
#print step
#print run
#print Reach
#print Safe
#print Retired

open Lean Elab Command in
/-- Every local or imported model constant that the statements of `roots` use, following
types and definition bodies (theorems' proofs are not followed), sorted, with hashes. -/
elab "#audit_closure " roots:ident* : command => do
  let env ← getEnv
  let ours (c : Name) : Bool :=
    match env.getModuleIdxFor? c with
    | some i => [`System, `Media, `Queue, `Receive, `Attachments, `Send, `Group, `Identity, `Resend].contains (env.header.moduleNames[i.toNat]!).getRoot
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

#audit_closure SessionPolicy.action_rule SessionPolicy.disclosed SessionPolicy.no_upgrade SessionPolicy.revocation SessionPolicy.retried SessionPolicy.approved SessionPolicy.submitted SessionPolicy.protected_history SessionPolicy.preserved SessionPolicy.idempotent SessionPolicy.retired SessionPolicy.no_rebind SessionPolicy.wrong_owner SessionPolicy.scenario Handoffs.rollback Handoffs.same_revision Handoffs.order Handoffs.local_only Handoffs.recipient Handoffs.size Handoffs.disclosure Handoffs.removed Handoffs.queued Handoffs.destination Handoffs.concurrent_description Handoffs.stale_state Handoffs.competing_description Handoffs.publication_requires_commit Handoffs.subtraction_fits Handoffs.no_retry Handoffs.consistent Handoffs.retry_after_loss Handoffs.no_third Handoffs.deadline Handoffs.replay_delete Handoffs.restored Handoffs.scenario Production.anonymous_target Production.conditioned Production.revoked Production.newest Production.retry_bound Production.deadline Production.once Production.caller Production.transaction Production.aborted Production.incomplete Production.resume Production.wrong_owner Production.retained Production.retry_unlink Production.isolation Production.replacement Production.scenario ResultABI.optional ResultABI.response ResultABI.decision ResultABI.scenario step_safe reachable_safe run_reachable at_most_one presentation_origin write_atomic interrupted crash_boundaries grant_iff grant_origin consumed_stays_closed crash_after_no_retry no_access_after_commit retire_close retire_unlink retired_step retired_run retired_ignored progress time_advance time_no_revival reboot_expired notice_authority stale_notice drained_all stalled_blocks cleanup_pending Lifecycle.rejected Lifecycle.erased Lifecycle.closed Lifecycle.withdrawn Lifecycle.no_late_effects Lifecycle.expired Recovery.atomic Recovery.rollback Recovery.once Recovery.held Recovery.ordered Recovery.stale Recovery.privacy_from_record Disclosure.consecutive Disclosure.promotion Disclosure.removed Disclosure.audience Disclosure.permission Disclosure.live_grant Disclosure.excluded Disclosure.fresh_export Continuity.preserved Continuity.no_refund Continuity.saturation Interleaving.monotone Interleaving.no_regression Interleaving.unchanged Interleaving.converge Interleaving.snapshot Interleaving.record_boundary Interleaving.current_only Interleaving.revoked Interleaving.disagreement Interleaving.purge Interleaving.recovery Interleaving.combined Interleaving.transfer Interleaving.equal_version Interleaving.join_correct Interleaving.compile_correct Interleaving.group_projection Interleaving.resend_exact Interleaving.view_once_exact Interleaving.queue_exact Interleaving.Arm64.leaves Interleaving.explicit_duration Transitions.select_correct Transitions.lower_correct Transitions.no_wrap Transitions.explicit_installs Transitions.versions Transitions.responses Transitions.install_iff Migration.unchanged Migration.access Migration.retry Transitions.render_correct Transitions.generated_correct Decisions.member_rules Decisions.edit_rule Decisions.delete_rule Decisions.reaction_rule Decisions.receipt_rule RequestRecovery.atomic RequestRecovery.idempotent RequestRecovery.retries RequestRecovery.authority RequestRecovery.revoked TypedArm64.identity_correct TypedArm64.response_correct TypedArm64.local_correct TypedArm64.remote_correct Membership.monotone Membership.history Membership.gap Membership.equal_revision Membership.no_post Membership.termination Membership.invite Rows.live_iff Rows.trusted_iff Rows.member_iff Rows.refine Rows.isolation Composition.origin Composition.initial Composition.preserve Composition.history Composition.submitted Composition.cancelled Composition.commit_cut Composition.rollback_cut Composition.witnesses TypedArm64.catalog Queries.grant_row Queries.update_iff Queries.duplicate Queries.rollback Queries.scenario SQL.where_eq SQL.where_and SQL.inner SQL.ordered SQL.legacy SQL.visibility Composition.projection Composition.cancellation Composition.snapshot Composition.late_stop Representation.little_endian Representation.discriminators Representation.layout SQL.scenario Decisions.linked_sync Workflows.retired Workflows.closed Workflows.after_terminal Workflows.due Workflows.disclosure Workflows.mandatory Workflows.no_widening Workflows.journal Workflows.delivery Workflows.settle Workflows.conflict Workflows.group_convergence Workflows.protected_rows Workflows.restart_at_cut Workflows.scenario Authority.bound Authority.changed_identity Authority.same_snapshot Authority.once Authority.exact_notice Authority.invalidated Authority.erased Authority.historical Authority.history Authority.arrival_order Authority.cutover Authority.blocked_until_finish Authority.queue_quiet Authority.scenario Authority.wire_projection Authority.recovery Authority.replay_grant Decisions.review_rule Decisions.submission_rule Decisions.generation_rule Decisions.audience_rule Decisions.manifest_rule Recipients.review_iff Recipients.displayed_key Recipients.per_member Recipients.histories Recipients.competing Recipients.simultaneous Recipients.final_gate Recipients.changed_rejected Recipients.key_gate Recipients.reviewed_submission Recipients.witness Recipients.current_iff Recipients.delayed Recipients.overlapping Recipients.late_story Recipients.retry_list Recipients.untouched Recipients.reviewed_wire Dispatch.transfer_order Dispatch.authorized_wire Extracted.reviewIdentity_eq Extracted.submitIdentity_eq Extracted.senderGeneration_eq Extracted.storyAudience_eq Extracted.manifestBase_eq Extracted.acceptsLinkedSync_eq Extracted.mayRequest_eq Extracted.promote_eq Extracted.profileKey_eq Extracted.edit_eq Extracted.deletion_eq Extracted.reaction_eq Extracted.receipt_eq Dispatch.ordered Dispatch.route Dispatch.members Dispatch.logged Dispatch.self_only Dispatch.remote_key Dispatch.cut Dispatch.late Dispatch.history Dispatch.protected_path Dispatch.recovery Dispatch.last_owner Dispatch.scope_bound Dispatch.retirement Dispatch.reconnect Incoming.deletion Incoming.reaction Incoming.receipt Incoming.profile Incoming.preview Incoming.roundtrip Incoming.byte_range Incoming.varint_bound Incoming.target_frame Incoming.canonical_bytes Incoming.interval Incoming.occurrence Incoming.erased Incoming.same_original Incoming.alias Incoming.independent Incoming.conflicting Incoming.click_once Incoming.replaced Incoming.atomic Incoming.restart Incoming.restored_marker Incoming.exact_devices Incoming.complete_distribution Incoming.scoped_devices Incoming.bounded Incoming.conserved Incoming.counted BoundaryChecks.subtraction BoundaryChecks.span BoundaryChecks.flag_roundtrip BoundaryChecks.unknown BoundaryChecks.mute BoundaryChecks.session BoundaryChecks.isolation BoundaryChecks.single BoundaryChecks.shape BoundaryChecks.kind BoundaryChecks.backward BoundaryChecks.budget BoundaryChecks.partition BoundaryChecks.drop_extra BoundaryChecks.repeated BoundaryChecks.present_zero BoundaryChecks.shift BoundaryChecks.bounded BoundaryChecks.association BoundaryChecks.destinations BoundaryChecks.chain BoundaryChecks.invitation BoundaryChecks.remove_admin BoundaryChecks.competing BoundaryChecks.writeback BoundaryChecks.retry BoundaryChecks.concurrent BoundaryChecks.retirement BoundaryChecks.keep BoundaryChecks.cancelled BoundaryChecks.backoff SessionChecks.provenance SessionChecks.service SessionChecks.first SessionChecks.replacement SessionChecks.pending SessionChecks.late SessionChecks.recovery SessionChecks.retired SessionChecks.publication SessionChecks.destination SessionChecks.no_widening SessionChecks.revoked SessionChecks.approval SessionChecks.open_link SessionChecks.disabled SessionChecks.overnight SessionChecks.profile SessionChecks.without_profile SessionChecks.nonnegative SessionChecks.budget SessionChecks.checked_sub Delivery.order Delivery.exact_files Delivery.retry_rule Delivery.composed Delivery.retries Delivery.partial_success Delivery.overlap Delivery.publication_live Delivery.retained Delivery.recover Recipients.scenario Dispatch.scenario Incoming.scenario BoundaryChecks.scenario SessionChecks.scenario Delivery.scenario Acknowledgements.atomic Acknowledgements.uncertain Acknowledgements.durable Acknowledgements.exact_key Acknowledgements.mirror_latest Acknowledgements.monotone Acknowledgements.duplicate Acknowledgements.receipt_order Acknowledgements.history Acknowledgements.isolated Acknowledgements.partial_success Acknowledgements.migration_stable Acknowledgements.audience Acknowledgements.local_only Acknowledgements.lifecycle Acknowledgements.scenario LinkedSync.route LinkedSync.can_show LinkedSync.progressive LinkedSync.repeat_update LinkedSync.commute LinkedSync.permutation LinkedSync.three_replicas LinkedSync.metadata_only LinkedSync.duplicate_edit LinkedSync.missing_update LinkedSync.duplicate_original LinkedSync.expired_replay LinkedSync.pending_order LinkedSync.competing LinkedSync.closed_step LinkedSync.retained LinkedSync.view_once LinkedSync.deletion LinkedSync.expiration LinkedSync.scenario
#check @SessionPolicy.action_rule
#check @SessionPolicy.disclosed
#check @SessionPolicy.no_upgrade
#check @SessionPolicy.revocation
#check @SessionPolicy.retried
#check @SessionPolicy.approved
#check @SessionPolicy.submitted
#check @SessionPolicy.protected_history
#check @SessionPolicy.preserved
#check @SessionPolicy.idempotent
#check @SessionPolicy.retired
#check @SessionPolicy.no_rebind
#check @SessionPolicy.wrong_owner
#check @Handoffs.rollback
#check @Handoffs.same_revision
#check @Handoffs.order
#check @Handoffs.local_only
#check @Handoffs.recipient
#check @Handoffs.size
#check @Handoffs.disclosure
#check @Handoffs.removed
#check @Handoffs.queued
#check @Handoffs.destination
#check @Handoffs.concurrent_description
#check @Handoffs.stale_state
#check @Handoffs.competing_description
#check @Handoffs.publication_requires_commit
#check @Handoffs.subtraction_fits
#check @Handoffs.no_retry
#check @Handoffs.consistent
#check @Handoffs.retry_after_loss
#check @Handoffs.no_third
#check @Handoffs.deadline
#check @Handoffs.replay_delete
#check @Handoffs.restored
#check @Production.anonymous_target
#check @Production.conditioned
#check @Production.revoked
#check @Production.newest
#check @Production.retry_bound
#check @Production.deadline
#check @Production.once
#check @Production.caller
#check @Production.transaction
#check @Production.aborted
#check @Production.incomplete
#check @Production.resume
#check @Production.wrong_owner
#check @Production.retained
#check @Production.retry_unlink
#check @Production.isolation
#check @Production.replacement
#check @ResultABI.optional
#check @ResultABI.response
#check @ResultABI.decision
#check @Transitions.select_correct
#check @Transitions.lower_correct
#check @Transitions.no_wrap
#check @Transitions.explicit_installs
#check @Transitions.versions
#check @Transitions.responses
#check @Transitions.install_iff
#check @Migration.unchanged
#check @Migration.access
#check @Migration.retry
#check @TypedArm64.identity_correct
#check @TypedArm64.catalog
#check @TypedArm64.response_correct
#check @TypedArm64.local_correct
#check @TypedArm64.remote_correct
#check @Membership.monotone
#check @Membership.history
#check @Membership.gap
#check @Membership.equal_revision
#check @Membership.no_post
#check @Membership.termination
#check @Membership.invite
#check @Rows.live_iff
#check @Rows.trusted_iff
#check @Rows.member_iff
#check @Rows.refine
#check @Rows.isolation
#check @Composition.origin
#check @Composition.initial
#check @Composition.preserve
#check @Composition.history
#check @Composition.submitted
#check @Composition.cancelled
#check @Composition.commit_cut
#check @Composition.rollback_cut
#check @Composition.witnesses
#check @Transitions.render_correct
#check @Transitions.generated_correct
#check @Decisions.member_rules
#check @Decisions.edit_rule
#check @Decisions.delete_rule
#check @Decisions.reaction_rule
#check @Decisions.receipt_rule
#check @Queries.grant_row
#check @Queries.update_iff
#check @Queries.duplicate
#check @Queries.rollback
#check @Decisions.linked_sync
#check @Workflows.retired
#check @Workflows.closed
#check @Workflows.after_terminal
#check @Workflows.due
#check @Workflows.disclosure
#check @Workflows.mandatory
#check @Workflows.no_widening
#check @Workflows.journal
#check @Workflows.delivery
#check @Workflows.settle
#check @Workflows.conflict
#check @Workflows.group_convergence
#check @Workflows.protected_rows
#check @Workflows.restart_at_cut
#check @Authority.bound
#check @Decisions.review_rule
#check @Decisions.submission_rule
#check @Decisions.generation_rule
#check @Decisions.audience_rule
#check @Decisions.manifest_rule
#check @Recipients.review_iff
#check @Recipients.displayed_key
#check @Recipients.per_member
#check @Recipients.histories
#check @Recipients.competing
#check @Recipients.simultaneous
#check @Recipients.final_gate
#check @Recipients.changed_rejected
#check @Recipients.key_gate
#check @Recipients.reviewed_submission
#check @Recipients.witness
#check @Recipients.current_iff
#check @Recipients.delayed
#check @Recipients.overlapping
#check @Recipients.late_story
#check @Recipients.retry_list
#check @Recipients.untouched
#check @Recipients.reviewed_wire
#check @Dispatch.transfer_order
#check @Dispatch.authorized_wire
#check @Extracted.reviewIdentity_eq
#check @Extracted.submitIdentity_eq
#check @Extracted.senderGeneration_eq
#check @Extracted.storyAudience_eq
#check @Extracted.manifestBase_eq
#check @Extracted.acceptsLinkedSync_eq
#check @Extracted.mayRequest_eq
#check @Extracted.promote_eq
#check @Extracted.profileKey_eq
#check @Extracted.edit_eq
#check @Extracted.deletion_eq
#check @Extracted.reaction_eq
#check @Extracted.receipt_eq
#check @Dispatch.ordered
#check @Dispatch.route
#check @Dispatch.members
#check @Dispatch.logged
#check @Dispatch.self_only
#check @Dispatch.remote_key
#check @Dispatch.cut
#check @Dispatch.late
#check @Dispatch.history
#check @Dispatch.protected_path
#check @Dispatch.recovery
#check @Dispatch.last_owner
#check @Dispatch.scope_bound
#check @Dispatch.retirement
#check @Dispatch.reconnect
#check @Incoming.deletion
#check @Incoming.reaction
#check @Incoming.receipt
#check @Incoming.profile
#check @Incoming.preview
#check @Incoming.roundtrip
#check @Incoming.byte_range
#check @Incoming.varint_bound
#check @Incoming.target_frame
#check @Incoming.canonical_bytes
#check @Incoming.interval
#check @Incoming.occurrence
#check @Incoming.erased
#check @Incoming.same_original
#check @Incoming.alias
#check @Incoming.independent
#check @Incoming.conflicting
#check @Incoming.click_once
#check @Incoming.replaced
#check @Incoming.atomic
#check @Incoming.restart
#check @Incoming.restored_marker
#check @Incoming.exact_devices
#check @Incoming.complete_distribution
#check @Incoming.scoped_devices
#check @Incoming.bounded
#check @Incoming.conserved
#check @Incoming.counted
#check @BoundaryChecks.subtraction
#check @BoundaryChecks.span
#check @BoundaryChecks.flag_roundtrip
#check @BoundaryChecks.unknown
#check @BoundaryChecks.mute
#check @BoundaryChecks.session
#check @BoundaryChecks.isolation
#check @BoundaryChecks.single
#check @BoundaryChecks.shape
#check @BoundaryChecks.kind
#check @BoundaryChecks.backward
#check @BoundaryChecks.budget
#check @BoundaryChecks.partition
#check @BoundaryChecks.drop_extra
#check @BoundaryChecks.repeated
#check @BoundaryChecks.present_zero
#check @BoundaryChecks.shift
#check @BoundaryChecks.bounded
#check @BoundaryChecks.association
#check @BoundaryChecks.destinations
#check @BoundaryChecks.chain
#check @BoundaryChecks.invitation
#check @BoundaryChecks.remove_admin
#check @BoundaryChecks.competing
#check @BoundaryChecks.writeback
#check @BoundaryChecks.retry
#check @BoundaryChecks.concurrent
#check @BoundaryChecks.retirement
#check @BoundaryChecks.keep
#check @BoundaryChecks.cancelled
#check @BoundaryChecks.backoff
#check @SessionChecks.provenance
#check @SessionChecks.service
#check @SessionChecks.first
#check @SessionChecks.replacement
#check @SessionChecks.pending
#check @SessionChecks.late
#check @SessionChecks.recovery
#check @SessionChecks.retired
#check @SessionChecks.publication
#check @SessionChecks.destination
#check @SessionChecks.no_widening
#check @SessionChecks.revoked
#check @SessionChecks.approval
#check @SessionChecks.open_link
#check @SessionChecks.disabled
#check @SessionChecks.overnight
#check @SessionChecks.profile
#check @SessionChecks.without_profile
#check @SessionChecks.nonnegative
#check @SessionChecks.budget
#check @SessionChecks.checked_sub
#check @Delivery.order
#check @Delivery.exact_files
#check @Delivery.retry_rule
#check @Delivery.composed
#check @Delivery.retries
#check @Delivery.partial_success
#check @Delivery.overlap
#check @Delivery.publication_live
#check @Delivery.retained
#check @Delivery.recover
#check @Acknowledgements.atomic
#check @Acknowledgements.uncertain
#check @Acknowledgements.durable
#check @Acknowledgements.exact_key
#check @Acknowledgements.mirror_latest
#check @Acknowledgements.monotone
#check @Acknowledgements.duplicate
#check @Acknowledgements.receipt_order
#check @Acknowledgements.history
#check @Acknowledgements.isolated
#check @Acknowledgements.partial_success
#check @Acknowledgements.migration_stable
#check @Acknowledgements.audience
#check @Acknowledgements.local_only
#check @Acknowledgements.lifecycle
#check @LinkedSync.route
#check @LinkedSync.can_show
#check @LinkedSync.progressive
#check @LinkedSync.repeat_update
#check @LinkedSync.commute
#check @LinkedSync.permutation
#check @LinkedSync.three_replicas
#check @LinkedSync.metadata_only
#check @LinkedSync.duplicate_edit
#check @LinkedSync.missing_update
#check @LinkedSync.duplicate_original
#check @LinkedSync.expired_replay
#check @LinkedSync.pending_order
#check @LinkedSync.competing
#check @LinkedSync.closed_step
#check @LinkedSync.retained
#check @LinkedSync.view_once
#check @LinkedSync.deletion
#check @LinkedSync.expiration
#check @Authority.wire_projection
#check @Authority.recovery
#check @Authority.replay_grant
#check @Authority.changed_identity
#check @Authority.same_snapshot
#check @Authority.once
#check @Authority.exact_notice
#check @Authority.invalidated
#check @Authority.erased
#check @Authority.historical
#check @Authority.history
#check @Authority.arrival_order
#check @Authority.cutover
#check @Authority.blocked_until_finish
#check @Authority.queue_quiet
#check @SQL.where_eq
#check @SQL.where_and
#check @SQL.inner
#check @SQL.ordered
#check @SQL.legacy
#check @SQL.visibility
#check @Composition.projection
#check @Composition.cancellation
#check @Composition.snapshot
#check @Composition.late_stop
#check @Representation.little_endian
#check @Representation.discriminators
#check @Representation.layout
#check @RequestRecovery.atomic
#check @RequestRecovery.idempotent
#check @RequestRecovery.retries
#check @RequestRecovery.authority
#check @RequestRecovery.revoked
#check @Interleaving.explicit_duration
#check @Interleaving.equal_version
#check @Interleaving.join_correct
#check @Interleaving.compile_correct
#check @Interleaving.group_projection
#check @Interleaving.resend_exact
#check @Interleaving.view_once_exact
#check @Interleaving.queue_exact
#check @Interleaving.Arm64.leaves
#check @Interleaving.monotone
#check @Interleaving.no_regression
#check @Interleaving.unchanged
#check @Interleaving.converge
#check @Interleaving.snapshot
#check @Interleaving.record_boundary
#check @Interleaving.current_only
#check @Interleaving.revoked
#check @Interleaving.disagreement
#check @Interleaving.purge
#check @Interleaving.recovery
#check @Interleaving.combined
#check @Interleaving.transfer
#check @Recovery.atomic
#check @Recovery.rollback
#check @Recovery.once
#check @Recovery.held
#check @Recovery.ordered
#check @Recovery.stale
#check @Recovery.privacy_from_record
#check @Disclosure.consecutive
#check @Disclosure.promotion
#check @Disclosure.removed
#check @Disclosure.audience
#check @Disclosure.permission
#check @Disclosure.live_grant
#check @Disclosure.excluded
#check @Disclosure.fresh_export
#check @Continuity.preserved
#check @Continuity.no_refund
#check @Continuity.saturation
#check @Lifecycle.rejected
#check @Lifecycle.erased
#check @Lifecycle.closed
#check @Lifecycle.withdrawn
#check @Lifecycle.no_late_effects
#check @Lifecycle.expired
#check @time_advance
#check @time_no_revival
#check @reboot_expired
#check @notice_authority
#check @stale_notice
#check @drained_all
#check @stalled_blocks
#check @cleanup_pending

#check @step_safe
#check @reachable_safe
#check @run_reachable
#check @at_most_one
#check @presentation_origin
#check @write_atomic
#check @interrupted
#check @crash_boundaries
#check @grant_iff
#check @grant_origin
#check @consumed_stays_closed
#check @crash_after_no_retry
#check @no_access_after_commit
#check @retire_close
#check @retire_unlink
#check @retired_step
#check @retired_run
#check @retired_ignored
#check @progress

open Lean Elab Command in
/-- `collectAxioms` for each theorem, on one line each. -/
elab "#audit_axioms " roots:ident* : command => do
  for r in roots do
    let n ← liftCoreM <| realizeGlobalConstNoOverloadWithInfo r
    let axs ← liftCoreM <| collectAxioms n
    let axs := axs.qsort (fun a b => a.toString < b.toString)
    logInfo m!"{n} depends on axioms: [{", ".intercalate (axs.toList.map toString)}]"

#audit_axioms SessionPolicy.action_rule SessionPolicy.disclosed SessionPolicy.no_upgrade SessionPolicy.revocation SessionPolicy.retried SessionPolicy.approved SessionPolicy.submitted SessionPolicy.protected_history SessionPolicy.preserved SessionPolicy.idempotent SessionPolicy.retired SessionPolicy.no_rebind SessionPolicy.wrong_owner Handoffs.rollback Handoffs.same_revision Handoffs.order Handoffs.local_only Handoffs.recipient Handoffs.size Handoffs.disclosure Handoffs.removed Handoffs.queued Handoffs.destination Handoffs.concurrent_description Handoffs.stale_state Handoffs.competing_description Handoffs.publication_requires_commit Handoffs.subtraction_fits Handoffs.no_retry Handoffs.consistent Handoffs.retry_after_loss Handoffs.no_third Handoffs.deadline Handoffs.replay_delete Handoffs.restored Production.anonymous_target Production.conditioned Production.revoked Production.newest Production.retry_bound Production.deadline Production.once Production.caller Production.transaction Production.aborted Production.incomplete Production.resume Production.wrong_owner Production.retained Production.retry_unlink Production.isolation Production.replacement ResultABI.optional ResultABI.response ResultABI.decision step_safe reachable_safe run_reachable at_most_one presentation_origin write_atomic interrupted crash_boundaries grant_iff grant_origin consumed_stays_closed crash_after_no_retry no_access_after_commit retire_close retire_unlink retired_step retired_run retired_ignored progress time_advance time_no_revival reboot_expired notice_authority stale_notice drained_all stalled_blocks cleanup_pending Lifecycle.rejected Lifecycle.erased Lifecycle.closed Lifecycle.withdrawn Lifecycle.no_late_effects Lifecycle.expired Recovery.atomic Recovery.rollback Recovery.once Recovery.held Recovery.ordered Recovery.stale Recovery.privacy_from_record Disclosure.consecutive Disclosure.promotion Disclosure.removed Disclosure.audience Disclosure.permission Disclosure.live_grant Disclosure.excluded Disclosure.fresh_export Continuity.preserved Continuity.no_refund Continuity.saturation Interleaving.monotone Interleaving.no_regression Interleaving.unchanged Interleaving.converge Interleaving.snapshot Interleaving.record_boundary Interleaving.current_only Interleaving.revoked Interleaving.disagreement Interleaving.purge Interleaving.recovery Interleaving.combined Interleaving.transfer Interleaving.equal_version Interleaving.join_correct Interleaving.compile_correct Interleaving.group_projection Interleaving.resend_exact Interleaving.view_once_exact Interleaving.queue_exact Interleaving.Arm64.leaves Interleaving.explicit_duration Transitions.select_correct Transitions.lower_correct Transitions.no_wrap Transitions.explicit_installs Transitions.versions Transitions.responses Transitions.install_iff Migration.unchanged Migration.access Migration.retry Transitions.render_correct Transitions.generated_correct Decisions.member_rules Decisions.edit_rule Decisions.delete_rule Decisions.reaction_rule Decisions.receipt_rule RequestRecovery.atomic RequestRecovery.idempotent RequestRecovery.retries RequestRecovery.authority RequestRecovery.revoked TypedArm64.identity_correct TypedArm64.response_correct TypedArm64.local_correct TypedArm64.remote_correct Membership.monotone Membership.history Membership.gap Membership.equal_revision Membership.no_post Membership.termination Membership.invite Rows.live_iff Rows.trusted_iff Rows.member_iff Rows.refine Rows.isolation Composition.origin Composition.initial Composition.preserve Composition.history Composition.submitted Composition.cancelled Composition.commit_cut Composition.rollback_cut Composition.witnesses TypedArm64.catalog Queries.grant_row Queries.update_iff Queries.duplicate Queries.rollback SQL.where_eq SQL.where_and SQL.inner SQL.ordered SQL.legacy SQL.visibility Composition.projection Composition.cancellation Composition.snapshot Composition.late_stop Representation.little_endian Representation.discriminators Representation.layout Decisions.linked_sync Workflows.retired Workflows.closed Workflows.after_terminal Workflows.due Workflows.disclosure Workflows.mandatory Workflows.no_widening Workflows.journal Workflows.delivery Workflows.settle Workflows.conflict Workflows.group_convergence Workflows.protected_rows Workflows.restart_at_cut Authority.bound Authority.changed_identity Authority.same_snapshot Authority.once Authority.exact_notice Authority.invalidated Authority.erased Authority.historical Authority.history Authority.arrival_order Authority.cutover Authority.blocked_until_finish Authority.queue_quiet Authority.wire_projection Authority.recovery Authority.replay_grant Decisions.review_rule Decisions.submission_rule Decisions.generation_rule Decisions.audience_rule Decisions.manifest_rule Recipients.review_iff Recipients.displayed_key Recipients.per_member Recipients.histories Recipients.competing Recipients.simultaneous Recipients.final_gate Recipients.changed_rejected Recipients.key_gate Recipients.reviewed_submission Recipients.witness Recipients.current_iff Recipients.delayed Recipients.overlapping Recipients.late_story Recipients.retry_list Recipients.untouched Recipients.reviewed_wire Dispatch.transfer_order Dispatch.authorized_wire Extracted.reviewIdentity_eq Extracted.submitIdentity_eq Extracted.senderGeneration_eq Extracted.storyAudience_eq Extracted.manifestBase_eq Extracted.acceptsLinkedSync_eq Extracted.mayRequest_eq Extracted.promote_eq Extracted.profileKey_eq Extracted.edit_eq Extracted.deletion_eq Extracted.reaction_eq Extracted.receipt_eq Dispatch.ordered Dispatch.route Dispatch.members Dispatch.logged Dispatch.self_only Dispatch.remote_key Dispatch.cut Dispatch.late Dispatch.history Dispatch.protected_path Dispatch.recovery Dispatch.last_owner Dispatch.scope_bound Dispatch.retirement Dispatch.reconnect Incoming.deletion Incoming.reaction Incoming.receipt Incoming.profile Incoming.preview Incoming.roundtrip Incoming.byte_range Incoming.varint_bound Incoming.target_frame Incoming.canonical_bytes Incoming.interval Incoming.occurrence Incoming.erased Incoming.same_original Incoming.alias Incoming.independent Incoming.conflicting Incoming.click_once Incoming.replaced Incoming.atomic Incoming.restart Incoming.restored_marker Incoming.exact_devices Incoming.complete_distribution Incoming.scoped_devices Incoming.bounded Incoming.conserved Incoming.counted BoundaryChecks.subtraction BoundaryChecks.span BoundaryChecks.flag_roundtrip BoundaryChecks.unknown BoundaryChecks.mute BoundaryChecks.session BoundaryChecks.isolation BoundaryChecks.single BoundaryChecks.shape BoundaryChecks.kind BoundaryChecks.backward BoundaryChecks.budget BoundaryChecks.partition BoundaryChecks.drop_extra BoundaryChecks.repeated BoundaryChecks.present_zero BoundaryChecks.shift BoundaryChecks.bounded BoundaryChecks.association BoundaryChecks.destinations BoundaryChecks.chain BoundaryChecks.invitation BoundaryChecks.remove_admin BoundaryChecks.competing BoundaryChecks.writeback BoundaryChecks.retry BoundaryChecks.concurrent BoundaryChecks.retirement BoundaryChecks.keep BoundaryChecks.cancelled BoundaryChecks.backoff SessionChecks.provenance SessionChecks.service SessionChecks.first SessionChecks.replacement SessionChecks.pending SessionChecks.late SessionChecks.recovery SessionChecks.retired SessionChecks.publication SessionChecks.destination SessionChecks.no_widening SessionChecks.revoked SessionChecks.approval SessionChecks.open_link SessionChecks.disabled SessionChecks.overnight SessionChecks.profile SessionChecks.without_profile SessionChecks.nonnegative SessionChecks.budget SessionChecks.checked_sub Delivery.order Delivery.exact_files Delivery.retry_rule Delivery.composed Delivery.retries Delivery.partial_success Delivery.overlap Delivery.publication_live Delivery.retained Delivery.recover Acknowledgements.atomic Acknowledgements.uncertain Acknowledgements.durable Acknowledgements.exact_key Acknowledgements.mirror_latest Acknowledgements.monotone Acknowledgements.duplicate Acknowledgements.receipt_order Acknowledgements.history Acknowledgements.isolated Acknowledgements.partial_success Acknowledgements.migration_stable Acknowledgements.audience Acknowledgements.local_only Acknowledgements.lifecycle LinkedSync.route LinkedSync.can_show LinkedSync.progressive LinkedSync.repeat_update LinkedSync.commute LinkedSync.permutation LinkedSync.three_replicas LinkedSync.metadata_only LinkedSync.duplicate_edit LinkedSync.missing_update LinkedSync.duplicate_original LinkedSync.expired_replay LinkedSync.pending_order LinkedSync.competing LinkedSync.closed_step LinkedSync.retained LinkedSync.view_once LinkedSync.deletion LinkedSync.expiration
