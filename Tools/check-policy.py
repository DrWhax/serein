"""Check the reviewed Swift/Lean boundary, compare releases and test generated predicates."""
import argparse
import hashlib
import itertools
import json
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent
CORE = ROOT / "Packages/SignalCore/Sources/SignalCore"
TESTS = ROOT / "Packages/SignalCore/Tests/SignalCoreTests"
SYSTEM = ROOT / "Verification/System"
PINS = SYSTEM / "correspondence.json"
GENERATED = CORE.parent / "PolicyCore/VerifiedPolicy.generated.swift"

# Pin the complete files, including the code that assembles each decision's
# inputs and submits the result. A helper outside this list needs its own entry.
SOURCES = [
    "Account/Account", "Account/Unlinking", "Backups/BackupImport", "Contacts/ContactSync",
    "Messaging/ConversationState", "Messaging/MessageReceiver", "Messaging/MessageSender",
    "Messaging/Messenger", "Messaging/Messenger+Modifiers", "Stories/Messenger+Stories",
    "Messaging/GroupSender", "Messaging/MessageModifiers", "Messaging/SendLog",
    "Identity/Identity", "Messaging/GroupMessageGate", "StorageService/StorageRecords+Conversations",
    "StorageService/StorageService", "StorageService/StorageLocal", "Notifications/NotificationPolicy", "Stories/StoryStore",
    "Groups/GroupStore", "Groups/GroupsService+Modify", "Calling/CallingService+Group", "Calling/CallLinkRoster",
    "Database/ResourceAccounting", "Database/SignalDatabase", "Export/PlaintextExport",
    "Attachments/AttachmentDownloadManager", "Attachments/MessageAttachment", "Attachments/AttachmentCipher",
    "Messaging/Transitions.generated", "Messaging/PolicyAdapter", "Messaging/MessageStore",
    "Stickers/MessageStore+Stickers", "Groups/GroupChange",
    "Jobs/JobQueue", "Net/SocketManager", "Groups/GroupModel", "Groups/GroupsService",
    "Protocol/ProtocolStore", "Messaging/MessageStore+State",
]


def fingerprint():
    paths = [CORE / (name + ".swift") for name in SOURCES]
    paths += [SYSTEM/"System/ResultABI.lean", CORE/"Support/Crypto.swift",
              ROOT/"App/SignalSafe/Tests/SignalSafeSystemTests/NotificationPrivacyTests.swift"]
    paths += [TESTS/name for name in ("QueueConformanceTests.swift", "ResendConformanceTests.swift",
                                     "CryptoConformanceTests.swift")]
    paths += [SYSTEM/"System/Handoffs.lean", SYSTEM/"System/HandoffSyntax.lean",
              ROOT/"Tools/ExtractHandoffs.swift", TESTS/"GroupPublicationTests.swift"]
    paths += [SYSTEM/"System/LinkedSync.lean", CORE/"Messaging/LinkedTranscript.swift",
              TESTS/"LinkedSyncTests.swift", TESTS/"ReceiveMessageTests.swift", ROOT/"Tests/MockServer/harness.mjs",
              ROOT/"Tools/upstream-linked-sync.mjs", SYSTEM/"desktop-linked-sync.json"]
    paths += [SYSTEM/"System/Acknowledgements.lean", CORE/"Messaging/Acknowledgement.swift",
              TESTS/"AcknowledgementTests.swift", SYSTEM/"desktop-acknowledgements.json",
              ROOT/"Tools/upstream-acknowledgements.mjs"]
    paths += [SYSTEM/"System/Delivery.lean", CORE/"Messaging/DeliveryPlan.swift",
              CORE/"Messaging/Messenger+LongText.swift", CORE/"Messaging/SharedContacts.swift",
              TESTS/"DeliveryTests.swift", SYSTEM/"desktop-delivery.json", ROOT/"Tools/upstream-delivery.mjs"]
    paths += [SYSTEM/"System/SessionChecks.lean", SYSTEM/"System/CollectionSyntax.lean",
              SYSTEM/"desktop-profiles.json", ROOT/"Tools/ExtractCollections.swift",
              ROOT/"Tools/upstream-profiles.mjs", ROOT/"Tools/sandbox-probe/host/main.swift",
              ROOT/"Tools/check-sandbox-profile.sh", CORE.parent/"MessageParsing/ParserChild.swift",
              CORE/"Messaging/UploadGrant.swift", CORE/"Account/PasswordRotation.swift",
              CORE/"Groups/GroupLinks.swift", CORE/"Notifications/NotificationProfiles.swift",
              CORE/"Attachments/AttachmentServices.swift", TESTS/"SessionChecksTests.swift"]
    paths += [ROOT/"Packages/SignalMediaService/Sources/MediaXPCInterface"/(name+".swift")
              for name in ("ChannelReply","XPCPeer","XPCTransport","Wire")]
    paths += [SYSTEM/"System/BoundaryChecks.lean", SYSTEM/"System/BoundarySyntax.lean",
              ROOT/"Tools/ExtractBoundaries.swift", ROOT/"Tools/check-rich-text.sh",
              ROOT/"Tools/RichTextProbe.swift", ROOT/"Tools/upstream-ranges.mjs", SYSTEM/"desktop-ranges.json",
              ROOT/"Packages/SignalUI/Sources/SignalUI/Components/Conversation/BodyRanges.swift",
              ROOT/"Packages/SignalText/Sources/SignalText/LinkPreviewURLs.swift",
              ROOT/"Packages/SignalMediaService/Sources/WebFetch/DestinationPolicy.swift",
              ROOT/"Packages/SignalMediaService/Sources/LinkPreviewFetcher/LinkPreviewFetcher.swift",
              CORE/"Messaging/BodyRanges.swift", CORE/"Messaging/ConversationJob.swift",
              CORE/"LinkPreviews/MessageStore+Previews.swift", CORE/"Groups/GroupActions.swift",
              CORE/"StorageService/StorageWriteBack.swift", CORE/"StorageService/StorageRecords+Tables.swift",
              TESTS/"BoundaryChecksTests.swift", TESTS/"MessageParserTests.swift"]
    paths += [CORE.parent/"MessageParsing"/(name+".swift") for name in ("ProtoTree","TreeDecoder","TreeVisitor")]
    paths += [SYSTEM/"System/Incoming.lean", SYSTEM/"System/Adapters.lean",
              ROOT/"Tools/ExtractAdapters.swift", CORE/"Messaging/GroupSender+CallLinks.swift",
              CORE/"Messaging/InboundTimestamps.swift", CORE/"Messaging/Messenger+Quotes.swift",
              CORE.parent/"MessageParsing/MessageParser.swift", CORE/"Backups/LinkAndSync+Client.swift",
              TESTS/"IncomingTests.swift", TESTS/"LinkAndSyncTests.swift", TESTS/"CallLinkEndorsementTests.swift",
              ROOT/"App/SignalSafe/Tests/SignalSafeSystemTests/SignalSafeSystemTests.swift"]
    paths += [SYSTEM/"System/Dispatch.lean", SYSTEM/"System/Extracted.lean",
              ROOT/"Tools/ExtractDecisions.swift", ROOT/"Tools/extract-decisions.sh",
              CORE.parent/"SignalProtos/SignalService.pb.swift", CORE/"Attachments/AttachmentStore.swift",
              ROOT/"Packages/SignalRingRTC/Sources/SignalRingRTC/GroupCall.swift",
              TESTS/"DispatchTests.swift", TESTS/"SystemStoreConformanceTests.swift"]
    paths += [CORE/"Messaging/Messenger+IdentityApproval.swift",
              ROOT/"App/SignalSafe/Sources/SignalSafe/IdentityReview.swift",
              ROOT/"App/SignalSafe/Sources/SignalSafe/SignalSession.swift",
              TESTS/"RecipientTests.swift", SYSTEM/"System/Recipients.lean",
              ROOT/"Verification/Identity/Identity/Retained.lean", ROOT/"Verification/Send/Send/Fanout.lean",
              SYSTEM/"InstructionReview.lean"]
    paths += [GENERATED, CORE.parent.parent / "Package.swift", ROOT / "Tools/check-policy-arm64.py"]
    paths += [SYSTEM / "System" / (name + ".lean") for name in ("Interleaving", "Swift", "Disclosure", "Recovery", "Continuity", "PolicyArm64")]
    paths += [SYSTEM / "Main.lean", ROOT / "Tools/generate-policy.sh"]
    rtc = ROOT/"Packages/SignalRingRTC/Sources"
    paths += [SYSTEM/"System/SessionPolicy.lean", TESTS/"ProfileSubmissionTests.swift",
              TESTS/"AsyncBoundaryMigrationTests.swift", CORE/"Database/SignalDatabase.swift",
              CORE/"Calling/CallingService.swift", ROOT/"Verification/CallBoundary/CallBoundary/Origin.lean",
              rtc/"SignalRingRTC/RingRTC.swift", rtc/"SignalRingRTC/RingRTC+Events.swift",
              rtc/"SignalRingRTC/Endpoint.swift", rtc/"SwiftCallingServiceAdapter/EndpointGroupRoom.swift",
              rtc/"CallXPC/CallXPC.swift"]
    paths += [SYSTEM/"System/Production.lean", TESTS/"ProductionTests.swift", CORE/"Net/SocketManager+Profiles.swift",
              CORE/"Profiles/ProfilesV2.swift", CORE/"Groups/GroupsService+Modify.swift", CORE/"Groups/GroupLinks.swift",
              CORE/"Database/KeychainKeyStore.swift", CORE.parent/"MessageParsing/BackupStreaming.swift",
              CORE/"Attachments/AttachmentStore.swift", CORE/"Backups/LinkAndSync+Client.swift",
              TESTS.parent/"KeychainLifecycle/KeychainLifecycleTests.swift", ROOT/"Tools/check-keychain.sh",
              ROOT/"Tools/upstream-group-retries.mjs", ROOT/"Verification/CallBoundary/CallBoundary/Poll.lean",
              ROOT/"Packages/SignalRingRTC/Sources/SwiftCallingServiceAdapter/GroupHTTP.swift",
              ROOT/"Packages/SignalRingRTC/Tests/SignalRingRTCTests/GroupHTTPConformanceTests.swift"]
    paths += [SYSTEM / "Independent.lean", SYSTEM / "arm64-reference.json", ROOT / "Tools/check-independent-isa.py"]
    paths += [SYSTEM / name for name in ("Frames.lean", "TimerPaths.lean", "TracePaths.lean")]
    paths += [ROOT / "Tools/arm64-bundle.py", ROOT / "Tools/verify-release.py"]
    paths += [SYSTEM / "EndToEnd.lean", SYSTEM / "CompilerProbe.lean", SYSTEM / "System/Queries.lean",
              TESTS / "QueryBoundaryTests.swift"]
    paths += [SYSTEM / "System" / (name + ".lean") for name in ("SQL", "Representation", "Submission")]
    paths += [SYSTEM/"Simulation.lean", SYSTEM/"System/Workflows.lean", TESTS/"WorkflowTests.swift"]
    paths += [SYSTEM/"Execution.lean", SYSTEM/"System/Authority.lean", TESTS/"AuthorityTests.swift", SYSTEM/"handoffs.txt",
              SYSTEM/"desktop-authority.json", ROOT/"Tools/upstream-authority.mjs",
              CORE/"SignalClient.swift", CORE/"Attachments/PendingFileDeleter.swift",
              ROOT/"App/SignalSafe/Sources/SignalSafe/AppDelegate.swift",
              ROOT/"App/SignalSafe/Sources/SignalSafeSystem/SystemNotifications.swift"]
    paths += [SYSTEM / "System" / (name + ".lean") for name in
              ("TypedArm64", "Membership", "Rows", "Composition", "CompositionCases")]
    paths += [TESTS / (name + ".swift") for name in
              ("ComposedSubmissionTests", "PersistentReplayTests", "MembershipLifecycleTests")]
    paths += [ROOT / "Verification/Send/Send/Submission.lean", ROOT / "Verification/Queue/Queue/Model.lean",
              ROOT / "Verification/Receive/Receive/Model.lean", ROOT / "Verification/Group/Group/Model.lean"]
    paths += [SYSTEM / "System" / (name + ".lean") for name in ("Rendered", "RequestRecovery", "Decisions", "Native")]
    paths += [SYSTEM / "bindings.txt", ROOT / "Tools/PolicyBindings.swift", ROOT / "Tools/check-bindings.sh",
              ROOT / "Tools/TransitionProbe.swift", ROOT / "Tools/check-transitions.py",
              ROOT / "Tools/upstream-histories.mjs", ROOT / "Tools/desktop-drift.py", ROOT / "Tools/build-evidence.py"]
    paths += [SYSTEM / "System/Transitions.lean", SYSTEM / "System/Migration.lean",
              SYSTEM / "desktop-scenarios.json", ROOT / "Tools/upstream-scenarios.mjs",
              ROOT / "Tools/check-linked-policies.py", ROOT / "Tools/build-app.sh",
              TESTS / "DesktopScenarioTests.swift", TESTS / "AsyncBoundaryMigrationTests.swift"]
    paths += [SYSTEM / "storage-merge.json", ROOT / "Tools/upstream-desktop.txt", ROOT / "Tools/upstream-storage-merge.mjs",
              TESTS / "StorageWriteTests.swift", TESTS / "ContinuityConformanceTests.swift"]
    paths += [TESTS / name for name in ("InterleavingTests.swift", "SFUAdmissionConformanceTests.swift",
                                       "DesktopDecisionTests.swift", "ConversationStateTests.swift")]
    paths += [SYSTEM / "desktop-decisions.json", ROOT / "Tools/upstream-decisions.mjs",
              ROOT / "App/SignalSafe/Sources/SignalSafe/MessageActions.swift",
              ROOT / "Verification/Identity/Identity/Model.lean", ROOT / "Verification/Modifiers/Modifiers/Model.lean"]
    return {str(p.relative_to(ROOT)): hashlib.sha256(p.read_bytes()).hexdigest() for p in paths}


def check(note=None):
    current = fingerprint()
    old = json.loads(PINS.read_text()) if PINS.exists() else {}
    baseline = old.get("files", {})
    changed = sorted(p for p in set(current) | set(baseline) if current.get(p) != baseline.get(p))
    if not changed:
        return
    for p in changed:
        print("Policy boundary changed:", p)
    if not note:
        raise SystemExit("Review the model, adapter and tests. Record the decision with python3 Tools/check-policy.py --review 'reason'.")
    if not note.strip():
        raise SystemExit("A review explanation is required")
    PINS.write_text(json.dumps({"review": note, "files": current}, indent=2, sort_keys=True) + "\n")


def compare(ref):
    # Compare to the working tree, including freshly added policy sources.
    commit = subprocess.check_output(["git", "rev-parse", "--verify", "--end-of-options", ref + "^{commit}"],
                                     cwd=ROOT, text=True).strip()
    old = subprocess.check_output(["git", "ls-tree", "-r", commit], cwd=ROOT, text=True)
    blobs = {row.split("\t", 1)[1]: row.split("\t", 1)[0].split()[-1] for row in old.splitlines()}
    for p in fingerprint():
        if p not in blobs:
            print("added", p)
        elif subprocess.check_output(["git", "hash-object", "--", p], cwd=ROOT, text=True).strip() != blobs[p]:
            print("changed", p)
    subprocess.run(["git", "diff", "--ignore-submodules=dirty", "--stat", commit, "--",
                    "vendor/libsignal", "vendor/ringrtc", "Packages/SignalRingRTC", "Packages/SignalCore/Package.swift",
                    "Verification/System/audit-expected.txt"], cwd=ROOT, check=True)


def mutations():
    # Compile only isolated, pure truth functions. Nothing in the working tree
    # or in the Swift package is modified by this check.
    text = GENERATED.read_text()
    edits = {"&&": "||", "||": "&&", "!": ""}
    functions = re.findall(r"public static func (\w+)\(([^)]+)\) -> Bool", text)
    if len(functions) != 7:
        raise SystemExit("Expected seven generated policies")
    queries, calls = [], []
    for name, args in functions:
        labels = re.findall(r"(\w+): Bool", args)
        for bits in itertools.product((0, 1), repeat=len(labels)):
            queries.append(name + " " + " ".join(map(str, bits)))
            fields = ", ".join(f"{k}: {str(bool(v)).lower()}" for k, v in zip(labels, bits))
            calls.append(f"{name}({fields})")
    reference = subprocess.run([SYSTEM / ".lake/build/bin/oracle", "policy"], check=True, text=True,
                               input="\n".join(queries) + "\n", capture_output=True).stdout.splitlines()
    if len(reference) != 120 or len(reference) != len(queries) or set(reference) != {"0", "1"}:
        raise SystemExit("Invalid oracle output")
    body = text[text.index("enum VerifiedPolicy"):]
    variants = [body]
    for match in re.finditer(r"&&|\|\||!", body):
        variants.append(body[:match.start()] + edits[match.group()] + body[match.end():])
    if len(variants) < 2:
        raise SystemExit("No generated operations to test")
    with tempfile.TemporaryDirectory() as temp:
        path = Path(temp) / "main.swift"
        with path.open("w") as stream:
            for i, variant in enumerate(variants):
                print(variant.replace("VerifiedPolicy", f"Policy{i}"), file=stream)
            for i in range(len(variants)):
                for call in calls:
                    print(f"print(Policy{i}.{call} ? 1 : 0)", file=stream)
        result = subprocess.run(["swift", str(path)], check=True, capture_output=True, text=True).stdout.splitlines()
    n = len(reference)
    if len(result) != len(variants) * n or result[:n] != reference:
        raise SystemExit("Swift and Lean differ on baseline decisions")
    for i in range(1, len(variants)):
        if result[i*n:(i+1)*n] == reference:
            raise SystemExit(f"Undetected mutation {i}")
    print(f"Checked {n} inputs and detected all {len(variants)-1} single-operator mutations")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    mode = cli.add_mutually_exclusive_group()
    mode.add_argument("--review", metavar="EXPLANATION")
    mode.add_argument("--compare", metavar="RELEASE")
    mode.add_argument("--mutations", action="store_true")
    args = cli.parse_args()
    if args.compare:
        compare(args.compare)
    elif args.mutations:
        mutations()
    else:
        check(args.review)
