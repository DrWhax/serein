#!/bin/sh
# Composed view-once contract. Exercise storage, recovery, the public API and
# the app's gated presentation coordinator against the model.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
dir="$root/Verification/System"
cd "$dir"
if ! command -v lake >/dev/null 2>&1 && [ -f "$HOME/.elan/env" ]; then . "$HOME/.elan/env"; fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT TERM

echo "== 1. check sources"
if grep -rnE '\b(sorry|admit|native_decide|implemented_by|extern|unsafe|axiom)\b|skipKernelTC|ofReduceBool|debug\.' \
    --include='*.lean' System Main.lean System.lean Audit.lean Independent.lean Frames.lean InstructionReview.lean Simulation.lean Execution.lean EndToEnd.lean CompilerProbe.lean TimerPaths.lean TracePaths.lean; then
  echo "error: forbidden construct" >&2
  exit 1
fi
echo "== 2. lake build"
lake build > "$tmp/build" 2>&1 || { tail -80 "$tmp/build" >&2; exit 1; }

echo "== 3. audit"
"$root/Tools/generate-policy.sh" --check-built
python3 "$root/Tools/check-policy.py"
lake env lean Audit.lean > "$tmp/audit" 2>&1 || { tail -80 "$tmp/audit" >&2; exit 1; }
total=$(grep -c ' depends on axioms: ' "$tmp/audit")
bad=$(grep ' depends on axioms: ' "$tmp/audit" | sed 's/.* depends on axioms: \[\(.*\)\]$/\1/' | tr ',' '\n' | tr -d ' ' \
      | grep -vxE '(propext|Classical\.choice|Quot\.sound)?' || true)
if [ -n "$bad" ] || [ "$total" -eq 0 ]; then
  echo "error: unexpected axioms: $bad" >&2
  exit 1
fi
if [ "${UPDATE_EXPECTED:-}" = 1 ]; then cp "$tmp/audit" audit-expected.txt; fi
diff -u audit-expected.txt "$tmp/audit"
echo "$total theorems; $(grep -m1 ' definitions$' "$tmp/audit") in the audited closure"

echo "== 4. explorer (40000 schedules of 50 events)"
./.lake/build/bin/oracle explore 2026 40000 50 > "$tmp/raw"
grep -E '^(OK|FAIL) ' "$tmp/raw" | sed -E 's/^(OK|FAIL) ([A-Za-z0-9-]+).*/\2 \1/' > "$tmp/explore"
diff -u explore-expected.txt "$tmp/explore"
if grep -q ' FAIL$' "$tmp/explore"; then exit 1; fi
cat "$tmp/explore"

if [ "${SKIP_SWIFT:-}" = 1 ]; then echo "== 5. Swift: skipped"; exit 0; fi
echo "== 5. Swift: recovery, permissions, resource limits and viewer lifecycle"
export SEREIN_SYSTEM_ORACLE="$dir/.lake/build/bin/oracle"
sh "$root/Tools/check-bindings.sh"
if [ "$(uname -s)" = Darwin ]; then sh "$root/Tools/check-keychain.sh"; fi
sh "$root/Tools/extract-decisions.sh"
sh "$root/Tools/check-rich-text.sh"
python3 "$root/Tools/check-policy.py" --mutations
if [ "$(uname -s)-$(uname -m)" = Darwin-arm64 ]; then
  python3 "$root/Tools/check-policy-arm64.py"
else
  echo "PolicyCore object comparison requires Darwin arm64"
fi
if [ -e "$root/Signal-Desktop/.git" ]; then
  export SEREIN_GROUP_RETRIES="$tmp/group-retries.txt"
  export SEREIN_DESKTOP_HISTORIES="$tmp/histories.json"
  node "$root/Tools/upstream-storage-merge.mjs"
  test -s "$SEREIN_DESKTOP_HISTORIES"
  test -s "$SEREIN_GROUP_RETRIES"
else
  unset SEREIN_DESKTOP_HISTORIES SEREIN_GROUP_RETRIES
  echo "No Desktop reference checkout. Checking the pinned storage merge fixture in Swift."
fi
swift test --package-path "$root/Packages/SignalCore" --filter 'ProfileSubmissionTests|GroupPublicationTests|ProductionTests|LinkedSyncTests|syncTranscriptAndReceipts|AcknowledgementTests|DeliveryTests|SessionChecksTests|BoundaryChecksTests|sourceEpochs|IncomingTests|DispatchTests|reconnectScopes|RecipientTests|AuthorityTests|WorkflowTests|QueryBoundaryTests|PersistentReplayTests|MembershipLifecycleTests|ComposedSubmissionTests|DesktopScenarioTests|DesktopDecisionTests|InterleavingTests|SystemStoreConformanceTests|ViewOnceGrantTests|SystemLifecycleTests|AsyncBoundaryMigrationTests|ContinuityConformanceTests|GroupSendTokenTests|historyArrivesBeforeTheSessionStarts|aBadFrameIsSkipped|changeMadeWhileAnUploadIsOnItsWayIsNotLost|exportsAccountRecipientsChatsAndMessages|sameGroupConflictUsesPhoneRecord|conflictWithPhoneWriteIsMergedAndRetried' > "$tmp/store" 2>&1 ||
  { tail -80 "$tmp/store" >&2; exit 1; }
swift test --package-path "$root/App/SignalSafe" --filter 'SystemViewerTests|notificationDisclosureHistory' > "$tmp/viewer" 2>&1 ||
  { tail -80 "$tmp/viewer" >&2; exit 1; }
for name in authorizationCallers profileRevocationSchedules queuedProfileWithdrawal historicalGroupJobs \
    committedGroupNotices groupWriterReconciliation acceptedBeforeCommit durableRetryHistories restoredReplicaHistories linkedExpiryEdges \
    profileTransport modificationConflicts modificationRetries credentialRefreshScope responseTransactions streamTermination restoreRetry uploadRetention parserOwnership serviceIdentity channelReplacement scheduleHistory passwordRestart relinkInterrupt inviteLifecycle publishUpload uploadSubmission arrayExtraction adapterRegisters linkedResultEncoding groupUploadAudience deliveryRules deliveryRestart deliveryStories deliveryEdit deliveryCleanup deliveryDesktop deliveryCopies acknowledgementFlags acknowledgementCrash partialAcceptance legacyDeliveryMigration transcriptProjection acknowledgementHistories linkedPredicates linkedReplicaHistories linkedMetadata linkedEditChain linkedUpdateFlag linkedRetirement syncTranscriptAndReceipts sourceEpochs typedReplies parserReplyBudget nestedProjection extractedBoundaries groupActionHistories independentWriteBack retainedJobs persistedRetry previewRoute previewAssociation targetWire revisionIdentity contactOrdering notificationDisclosureHistory checkpointMatrix restoreAfterExit linkDevicePlan cumulativeRecords concurrentReservations requestProjection groupProjection transcriptCarriers transportCuts sharedPathOwnership interruptedSweep concurrentFileTransfer reconnectScopes reviewedCommit encryptionContinuity generationRetirement rosterHistories audienceHistories overlappingManifests writerIsolation delayedDisclosure boundAttempt responseHistories restoredMarkers retirementFence linkedSyncAuthority competingTimers profileCarriers durableRetry terminalHistory sendLogJoin receiptTransactions profileQueryRows swiftFieldLayout durableHandoffs abruptRecovery claimUsesCurrentRow finalReadAndSingleUse concurrentPublicOpens closeDropsViewer viewerHandoff committedGrantToViewer refusedVideoIsUnloaded clockAgainstLean sleepRollbackAndRestart quitDeadlineWhileDraining generatedLifecycle interruptedLeaseMigration \
    restoreAtCommit linkHoldsDelivery storageConflicts rosterTransitions profileAndStoryChanges profileResultAfterRotation exportPublication persistentLimits \
    tokensVerifyForExactlyTheRecipientsTheyWereBuiltFor historyArrivesBeforeTheSessionStarts aBadFrameIsSkipped \
    changeMadeWhileAnUploadIsOnItsWayIsNotLost exportsAccountRecipientsChatsAndMessages \
    timerSchedules delayedBlockSnapshots profileAndRevocation erasedCopies exportCrashRecovery combinedBudget \
    generatedDecisions independentCallEvidence memberGrantExpires desktopStorageMerge blockSnapshotFormats \
    desktopTimers desktopRequests desktopEdits desktopEditOrder desktopDeletes desktopIdentity \
    desktopGroupAndSync desktopAttachmentsAndStories desktopReactionsAndReceipts threeDeviceReplay migrationPrivacy interruptedRevocation \
    lifecycleReconciliation composedAuthorization \
    sameGroupConflictUsesPhoneRecord conflictWithPhoneWriteIsMergedAndRetried; do
  if ! grep -Fq "$name() passed" "$tmp/store" "$tmp/viewer"; then
    echo "error: $name did not pass" >&2
    exit 1
  fi
done
if [ -n "${SEREIN_DESKTOP_HISTORIES:-}" ]; then
  grep -Fx 'Desktop modification histories matched 3125 schedules' "$tmp/store" || { echo 'missing group retries' >&2; exit 1; }
  grep -Fq 'randomizedDesktopHistories() passed' "$tmp/store" || { echo 'missing randomized Desktop replay' >&2; exit 1; }
  grep -Fq 'persistentDesktopHistories() passed' "$tmp/store" || { echo 'missing SQLCipher Desktop replay' >&2; exit 1; }
fi
cat "$tmp/store" "$tmp/viewer" | grep -E 'Test run|passed after'
