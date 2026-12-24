#!/usr/bin/env python3
"""The release's QA gate.

  Tools/release-qa.py models             are the verification models complete and current?
  Tools/release-qa.py suggest <file>     the test files that use what <file> declares
  Tools/release-qa.py state              (Tools/qa.sh) the tree checked out, or why it does not count
  Tools/release-qa.py record <step> <log> <state>   (Tools/qa.sh) the step passed; <state> was before it
  Tools/release-qa.py gate               did every release step pass on exactly this commit?
  Tools/release-qa.py report             emit a JSON inventory and current release evidence

`models` reads the sources only (no build, a few seconds). It fails when a slice is incomplete
(a file, its script, its place in Tools/qa.sh or in the READMEs, its Swift conformance suite),
when a Lean file is not part of what is built, when a listed production file is gone, or when a security-relevant source file is in neither a model nor the
list of those without one (Verification/coverage.txt).

A record is for the code of one commit, with the pinned submodules checked out and nothing
uncommitted. Any change to the sources, the models or the scripts makes it stale, and `gate` says
which models that concerns. Documentation, and whole-line // comments in Swift, are not code: a change
to those alone keeps the records (except the lints', which read comments). The records are local files that Tools/qa.sh writes;
they guard against forgetting, not against someone who forges them.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import subprocess
import sys
import time

ROOT = Path(os.environ.get("SEREIN_QA_ROOT") or Path(__file__).resolve().parent.parent)
RECORDS = ROOT / ".build/qa/records"
MIN_AUDITED_STATEMENTS = 723
PERMITTED_AXIOMS = {"propext", "Classical.choice", "Quot.sound"}
# What ships from vendor/; the rest is reference material for tests.
SHIPPED = ["vendor/libsignal", "vendor/GRDB.swift"]
CONTRACT_PINS = ("libsignal", "ringrtc")
CONTRACT_TESTS = ("safetyNumbers", "hashesAndKDF", "attachmentsV2", "provisioningEnvelopes",
                  "endpointLifecycle", "agreesWithNativeEntropyCoderAndDecoder", "nativeRecoversMissingSwiftVideoFragmentWithULPFEC")
SCENARIOS = "Desktop scenarios groups=32 reactions=112 receipts=21 attachments=384 stories=16 sync=6 schedules=12"
AUTHORITY = "Desktop authority requests=144 restores=9"
HANDOFF_TESTS = {
    "lean:queue": ("cooperativeDrain",),
    "lean:receive": ("notificationRequestRoundTrip",),
    "lean:resend": ("acceptedDeviceLedger", "mockDeliveryLog"),
    "lean:callboundary": ("joinedDeviceConfirmation", "roomPollLifecycle", "pollCapacity", "callbackOrigins", "pollIDExhaustion"),
    "lean:crypto": ("primitiveEnvelopeContract",),
}
SCENARIO_TESTS = ("authorizationCallers", "profileRevocationSchedules", "queuedProfileWithdrawal", "historicalGroupJobs",
                  "committedGroupNotices", "groupWriterReconciliation", "acceptedBeforeCommit", "durableRetryHistories",
                  "restoredReplicaHistories", "linkedExpiryEdges", "profileTransport", "modificationConflicts", "modificationRetries", "credentialRefreshScope",
                  "responseTransactions", "streamTermination", "restoreRetry", "uploadRetention", "linkedSyncAuthority", "competingTimers", "profileCarriers", "durableRetry", "terminalHistory",
                  "parserOwnership", "serviceIdentity", "channelReplacement", "scheduleHistory", "passwordRestart",
                  "relinkInterrupt", "inviteLifecycle", "publishUpload", "uploadSubmission", "arrayExtraction",
                  "adapterRegisters", "linkedResultEncoding", "groupUploadAudience", "deliveryRules", "deliveryRestart", "deliveryStories",
                  "deliveryEdit", "deliveryCleanup", "deliveryDesktop", "deliveryCopies",
                  "acknowledgementFlags", "acknowledgementCrash", "partialAcceptance", "legacyDeliveryMigration", "transcriptProjection", "acknowledgementHistories",
                  "linkedPredicates", "linkedReplicaHistories", "linkedMetadata", "linkedEditChain", "linkedUpdateFlag", "linkedRetirement", "syncTranscriptAndReceipts",
                  "sourceEpochs", "typedReplies", "parserReplyBudget", "nestedProjection", "extractedBoundaries",
                  "groupActionHistories", "independentWriteBack", "retainedJobs", "persistedRetry",
                  "previewRoute", "previewAssociation",
                  "targetWire", "revisionIdentity", "contactOrdering", "notificationDisclosureHistory",
                  "checkpointMatrix", "restoreAfterExit", "linkDevicePlan", "cumulativeRecords", "concurrentReservations",
                  "requestProjection", "groupProjection", "transcriptCarriers", "transportCuts",
                  "sharedPathOwnership", "interruptedSweep", "concurrentFileTransfer", "reconnectScopes",
                  "reviewedCommit", "encryptionContinuity", "generationRetirement", "rosterHistories",
                  "audienceHistories", "overlappingManifests",
                  "writerIsolation", "delayedDisclosure", "boundAttempt", "responseHistories", "restoredMarkers", "retirementFence",
                  "sendLogJoin", "receiptTransactions", "profileQueryRows", "swiftFieldLayout",
                  "desktopGroupAndSync", "desktopAttachmentsAndStories", "desktopReactionsAndReceipts",
                  "threeDeviceReplay", "migrationPrivacy", "interruptedRevocation", "randomizedDesktopHistories",
                  "persistentDesktopHistories", "composedAuthorization", "lifecycleReconciliation",
                  "desktopTimers", "desktopRequests", "desktopEdits", "desktopEditOrder", "desktopDeletes",
                  "desktopIdentity", "desktopStorageMerge", "sameGroupConflictUsesPhoneRecord")
TYPED_EVIDENCE = "Typed ARM64: 133 audited instructions across 8 entries"
ISA_EVIDENCE = "Independent ARM64: 68 kernel proofs, 33858 timer executions"
ISA_CONTROL = "Independent ARM64: altered shared helper rejected by Lean"
ISA_OBLIGATIONS = ("Reconstructed timer paths: 20 audited symbolic theorems",
                   "Frame simulation: 4 kernel results across 70 linked ranges",
                   "Fault freedom and data independence: 12 kernel results across 70 linked ranges",
                   "Timer entry through return: 5 kernel results",
                   "Swift -Osize: identity, response and both symbolic timer cores checked by Lean",
                   "Register and stack audit: 70 ranges, 12 kernel results, 4480 ABI executions",
                   "Apple Silicon: 15390 native timer results matched the reference CPU")
HISTORIES = "Desktop histories 2048 schedules, 49152 events, 147456 replica comparisons"
BINDINGS = "Checked 35 Swift policy call sites"
HANDOFFS = "Checked 150 Swift handoff call sites"
EXTRACTION = "Checked 13 SwiftSyntax decisions and 6 profile-key paths"
ADAPTERS = "Checked 5 handwritten Swift adapters"
BOUNDARIES = ("Checked 8 group, delivery and linked projections with 8 negative controls",
              "Signed Keychain lifecycle passed", "Desktop modification histories matched 3125 schedules",
              "Checked 4 Swift switch, optional and range adapters",
              "Checked profile fields and the resource array loop",
              "Desktop delivery: 896 recipient decisions",
              "Desktop acknowledgements: 128 histories, 2304 transitions",
              "Desktop linked sync: 32 schedules, 3 replicas, 1440 transitions",
              "Desktop profiles: 960 clock observations in 5 time zones",
              "Desktop rich text: 256 UTF-16 histories",
              "Rich text: 256 Desktop, Swift and Lean UTF-16 comparisons passed")
POLICY_LEAVES = ("acceptsTimer", "storageSharing", "profile", "mayPost", "resend", "viewOnce", "attachment")
# With any of these set a step checks less, or accepts what it should compare.
WEAKENING = re.compile(r"^(SKIP_\w+|UPDATE_EXPECTED|SEREIN_\w+_(CASES|TRACES|ORACLE)|SEREIN_TEST_CALLING_APP)$")


def git(*args):
    r = subprocess.run(["git", "-C", str(ROOT), *args], capture_output=True, text=True)
    if r.returncode:
        raise SystemExit(f"error: git {' '.join(args)}: {r.stderr.strip()}")
    return r.stdout


def tracked(*paths):
    """Files git knows or would add (not the ignored ones)."""
    return sorted(f for f in set(git("ls-files", "-co", "--exclude-standard", "--", *paths).splitlines()) if (ROOT / f).is_file())


# MARK: the models


def scripts():
    """Slice → its verify script(s)."""
    found = {}
    for p in sorted((ROOT / "Tools").glob("verify-*.sh")):
        m = re.search(r'dir="\$root/Verification/([^"/]+)"', p.read_text())
        found.setdefault(m[1] if m else f"({p.name} names no slice)", []).append(p)
    return found


def qa_steps(kind):
    r = subprocess.run(["sh", str(ROOT / "Tools/qa.sh"), kind], capture_output=True, text=True)
    if r.returncode:
        raise SystemExit(f"error: Tools/qa.sh {kind}: {r.stderr.strip()}")
    return r.stdout.split()


DECLARED = re.compile(r"\b(?:class|struct|enum|actor|protocol|func|typealias|let|var|case)\s+([A-Za-z_]\w{3,})")


class Uses:
    """Which test files use what a source file, and no other, declares."""

    def __init__(self, sources, tests):
        self.declared = {f: set(DECLARED.findall((ROOT / f).read_text())) for f in sources if f.endswith(".swift")}
        count = {}
        for names in self.declared.values():
            for n in names:
                count[n] = count.get(n, 0) + 1
        self.own = {f: {n for n in names if count[n] == 1} for f, names in self.declared.items()}
        self.words = {t: set(re.findall(r"\w{4,}", (ROOT / t).read_text())) for t in tests}

    def by(self, source):
        hits = [(len(self.own.get(source, set()) & words), t) for t, words in self.words.items() if Path(t).stem.endswith("Tests")]
        return [Path(t).stem for n, t in sorted(hits, key=lambda x: (-x[0], x[1])) if n]


def sources_and_tests():
    files = tracked("Packages", "App")
    tests = [f for f in files if "/Tests/" in f and f.endswith(".swift")]
    return [f for f in files if "/Tests/" not in f and f.endswith((".swift", ".sb"))], tests


def coverage():
    """Verification/coverage.txt: folders, exceptions, file → (mark, names or reason)."""
    folders, skipped, rows, problems = [], [], {}, []
    for n, line in enumerate((ROOT / "Verification/coverage.txt").read_text().splitlines(), 1):
        if not line.strip() or line.startswith("#"):
            continue
        kind, _, rest = line.partition(" ")
        if kind == "folder":
            folders.append(rest.strip())
        elif kind == "except":
            path, _, why = rest.strip().partition("  ")
            skipped.append(path)
            if not why.strip():
                problems.append(f"coverage.txt:{n}: {path} is left out without a reason")
        else:
            path, _, what = line.partition("  ")
            what = what.strip()
            if path in rows:
                problems.append(f"coverage.txt:{n}: {path} is listed twice")
            mark = what[:1] if re.match(r"[-!]( |$)", what) else "model"
            rows[path] = (mark, what[2:].strip() if mark != "model" else what)
            if not rows[path][1]:
                problems.append(f"coverage.txt:{n}: nothing said about {path}")
    return folders, skipped, rows, problems


def validate_basis(row, statements):
    kind, basis, residual = row["disposition"], row["basis"], row["residual"]
    if kind not in ("proof", "comparison", "assumption"):
        return "invalid disposition"
    if not isinstance(basis, list) or not all(isinstance(t, str) and t in statements for t in basis):
        return "unknown audited statement"
    if len(set(basis)) != len(basis):
        return "duplicate audited statement"
    if kind == "assumption":
        if not isinstance(residual, str) or not residual.strip():
            return "missing residual assumption"
    elif residual is not None:
        return "a checked result cannot hide a residual assumption"
    if kind == "proof" and not basis:
        return "proof requires an audited statement"
    if kind == "comparison" and not row["test"]:
        return "comparison requires a Swift fixture"
    return None


def production_paths(rows, paths):
    """Require an explicit link to shipping code, even for external assumptions."""
    ids = {row["id"] for row in rows}
    if not isinstance(paths,dict) or paths.keys() != ids:
        return ["obligation-paths.json: missing or stale obligation"]
    issues = []
    for row in rows:
        sources = paths[row["id"]]
        if (not isinstance(sources,list) or not sources or not all(isinstance(s,str) for s in sources)
                or len(set(sources)) != len(sources)):
            issues.append(f'{row["id"]}: invalid or duplicate production paths')
            continue
        for name in sources:
            path = ROOT/name
            if (not re.fullmatch(r"(?:App|Packages)/[^/]+/Sources/[A-Za-z0-9_+./-]+\.swift", name)
                    or ".." in Path(name).parts or not path.is_file()
                    or not path.resolve().is_relative_to(ROOT.resolve())):
                issues.append(f'{row["id"]}: missing production source {name}')
        row["sources"] = sources
    return issues


def assumptions(slices, tests):
    """Checked-in obligations. A test reference is supporting evidence, never a proof."""
    path = ROOT / "Verification/assumptions.json"
    try:
        rows = json.loads(path.read_text())
    except (OSError, ValueError):
        return [], ["assumptions.json: missing or invalid JSON"]
    if not isinstance(rows, list):
        return [], ["assumptions.json: expected a list"]
    problems, ids, covered = [], set(), set()
    fields = {"id", "model", "owner", "claim", "enforcement", "test"}
    reviewed = {"basis","disposition","residual"} if "System" in slices else set()
    audits = {}
    suites = {Path(t).stem for t in tests}
    for n, row in enumerate(rows, 1):
        where = f"assumptions.json entry {n}"
        if not isinstance(row, dict) or set(row) != fields | reviewed or not all(
                isinstance(row[k], str) and row[k].strip() for k in fields - {"test"}):
            problems.append(f"{where}: expected nonempty id, model, owner, claim, enforcement and a test or null")
            continue
        model, name, test = row["model"], row["id"], row["test"]
        if model not in slices or not re.fullmatch(re.escape(model) + r"\.[a-z][a-z0-9-]*", name):
            problems.append(f"{where}: unknown model or invalid id {name}")
        if name in ids:
            problems.append(f"{where}: duplicate id {name}")
        ids.add(name)
        if test is not None and (not isinstance(test, str) or test not in suites):
            problems.append(f"{where}: unknown Swift test file {test}")
        if reviewed and model in slices:
            if model not in audits:
                audit = ROOT / "Verification" / model / "audit-expected.txt"
                audits[model] = {s.split(" depends on axioms: ")[0] for s in audit.read_text().splitlines()
                                 if " depends on axioms: " in s} if audit.is_file() else set()
            reason = validate_basis(row, audits[model])
            if reason:
                problems.append(f"{name}: {reason}")
        covered.add(model)
    for name in sorted(set(slices) - covered):
        problems.append(f"assumptions.json: no obligations listed for {name}")
    if reviewed and not problems:
        try:
            paths = json.loads((ROOT/"Verification/obligation-paths.json").read_text())
            problems.extend(production_paths(rows,paths))
        except (OSError,ValueError):
            problems.append("obligation-paths.json: missing or invalid JSON")
    return rows if not problems else [], problems


def audit_inventory(files):
    """Count distinct, fully qualified roots. Each slice still checks its live Lean output."""
    names, errors = set(), []
    for path in files:
        for number, line in enumerate(path.read_text().splitlines(), 1):
            if " depends on axioms: " not in line:
                continue
            where = f"{path.parent.name}/{path.name}:{number}"
            match = re.fullmatch(r"(\S+) depends on axioms: \[([^\]]*)\]", line)
            if not match:
                errors.append(f"{where}: malformed axiom list")
                continue
            name, raw = match.groups()
            axioms = {a.strip() for a in raw.split(",")} if raw else set()
            if not axioms <= PERMITTED_AXIOMS:
                errors.append(f"{where}: unexpected axioms for {name}: {sorted(axioms - PERMITTED_AXIOMS)}")
            if name in names:
                errors.append(f"{where}: duplicate audited statement {name}")
            names.add(name)
    if len(names) < MIN_AUDITED_STATEMENTS:
        errors.append(f"Only {len(names)} distinct audited statements, minimum {MIN_AUDITED_STATEMENTS}")
    return errors


def check_models():
    problems = []
    say = problems.append
    verification = ROOT / "Verification"
    slices = sorted(p.parent.name for p in verification.glob("*/lakefile.toml"))
    for p in sorted(x for x in verification.iterdir() if x.is_dir() and x.name not in slices):
        if any(p.rglob("*.lean")):
            say(f"Verification/{p.name} has Lean files but no lakefile.toml")
    by_slice = scripts()
    if "System" in slices:
        problems += audit_inventory(verification.glob("*/audit-expected.txt"))
        boundary = subprocess.run([sys.executable, str(ROOT / "Tools/check-policy.py")],
                                  cwd=ROOT, capture_output=True, text=True)
        if boundary.returncode:
            say("System policy correspondence: " + (boundary.stdout + boundary.stderr).strip())
    for name in sorted(set(by_slice) - set(slices)):
        say(f"{by_slice[name][0].name}: its slice {name} does not exist")
    release = qa_steps("--release")
    readme, qa = (verification / "README.md").read_text(), (ROOT / "QA.md").read_text()
    sources, tests = sources_and_tests()
    problems += assumptions(slices, tests)[1]
    rig = {t: (ROOT / t).read_text() for t in tests}
    toolchains = {}
    for s in slices:
        d = verification / s
        for f in ["Main.lean", "Audit.lean", f"{s}.lean", "README.md", "lean-toolchain", "lake-manifest.json", "audit-expected.txt", "explore-expected.txt"]:
            if not (d / f).is_file() or not (d / f).read_text().strip():
                say(f"{s}: {f} is missing or empty")
        if (d / "lean-toolchain").is_file():
            toolchains.setdefault((d / "lean-toolchain").read_text().strip(), []).append(s)
        if (d / f"{s}.lean").is_file():
            reached, todo = set(), [d / f"{s}.lean", d / "Main.lean"]
            while todo:
                p = todo.pop()
                if p in reached or not p.is_file():
                    continue
                reached.add(p)
                todo += [d / (m.replace(".", "/") + ".lean") for m in re.findall(r"^import (\S+)", p.read_text(), re.M)]
            for p in sorted((d / s).rglob("*.lean")):
                if p not in reached:
                    say(f"{s}: {p.relative_to(d)} is imported by nothing, so its proofs are not checked")
        if (d / "audit-expected.txt").is_file() and " depends on axioms: " not in (d / "audit-expected.txt").read_text():
            say(f"{s}: audit-expected.txt has no theorem")
        own = by_slice.get(s, [])
        if len(own) != 1:
            say(f"{s}: {len(own)} verify scripts (one is needed: Tools/verify-….sh with its dir)")
            continue
        script = own[0]
        text = script.read_text()
        step = "lean:" + script.stem[len("verify-"):]
        if step not in release:
            say(f"{s}: {step} is not a release step of Tools/qa.sh")
        if f"`Tools/{script.name}`" not in readme:
            say(f"{s}: not in the table of Verification/README.md")
        if f"`{step}`" not in qa:
            say(f"{s}: {step} is not in QA.md")
        for need, what in [("lake build", "does not build the proofs"), ("audit-expected.txt", "does not compare the audit"),
                           ("oracle explore", "does not run the explorer"), ("swift test", "does not run Swift against the model")]:
            if need not in text:
                say(f"{s}: {script.name} {what}")
        if not any(f"Verification/{s}" in body and "available" in body for body in rig.values()):
            say(f"{s}: no Swift conformance suite names Verification/{s}")
    if len(toolchains) > 1:
        say("different Lean toolchains: " + "; ".join(f"{t}: {', '.join(v)}" for t, v in sorted(toolchains.items())))

    folders, skipped, rows, wrong = coverage()
    problems += wrong
    uses = Uses(sources, tests)
    under = lambda f, d: f.startswith(d.rstrip("/") + "/")
    for d in folders + skipped:
        if not (ROOT / d).is_dir():
            say(f"coverage.txt: {d} is gone")
    for f in sources:
        if f.endswith(".swift") and any(under(f, d) for d in folders) and not any(under(f, d) for d in skipped) and f not in rows:
            say(f"{f}: no model covers it and nothing says why (Verification/coverage.txt)")
    for f, (mark, what) in rows.items():
        if f not in sources:
            say(f"coverage.txt: {f} is gone: the model or the list is stale")
        elif mark == "model":
            for s in what.split():
                if s not in slices:
                    say(f"coverage.txt: {f}: no slice {s}")
        elif mark == "-":
            by = uses.by(f)
            for t in what.split():
                if t not in by:
                    say(f"coverage.txt: {f}: {t} does not use what it declares")
    for s in slices:
        if not any(m == "model" and s in w.split() for m, w in rows.values()):
            say(f"coverage.txt: no file names {s}")
    return problems, f"{len(slices)} models; {sum(m == 'model' for m, _ in rows.values())} files modelled, " \
                     f"{sum(m == '-' for m, _ in rows.values())} only tested, {sum(m == '!' for m, _ in rows.values())} with a reason"


# MARK: the record


def state():
    """The git tree checked out, and what differs from it."""
    dirt = [l for l in git("status", "--porcelain", "--untracked-files=no", "--", ".", ":!vendor").splitlines()]
    # An untracked source is compiled like any other.
    dirt += [f"?? {f}" for f in git("ls-files", "-o", "--exclude-standard", "--", "Packages", "App", "Verification", "Tools").splitlines()]
    for v in [*SHIPPED, "vendor/ringrtc"]:
        pinned = git("ls-tree", "HEAD", "--", v).split()
        if not pinned:
            continue
        there = subprocess.run(["git", "-C", str(ROOT / v), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
        if (ROOT / v / ".git").exists() and there != pinned[2]:
            dirt.append(f"{v} is at {there[:12]}, not the pinned {pinned[2][:12]}")
    return git("rev-parse", "HEAD^{tree}").strip(), dirt


def uncommented(text):
    """Swift without its whole-line // comments, or as it is where that is not certain: a line like
    that inside a multi-line string is content, and may end a /* comment."""
    if "/*" in text or "#/" in text:
        return text
    out, inside = [], False
    for line in text.split("\n"):
        bare = line.strip()
        if not inside and bare.startswith("//") and "swift-tools-version" not in bare:
            continue
        out.append(line)
        # A multi-line string opens at the end of a line and closes at the start of one.
        rest = bare
        if inside and re.match(r'"""', rest):
            inside, rest = False, rest[3:].lstrip("#")
        if '"""' in rest:
            if inside or rest.count('"""') != 1 or not rest.endswith('"""') or "//" in rest:
                return text
            inside = True
    return text if inside else "\n".join(out)


def key(step):
    """What a record of this step is for, given a clean checkout."""
    if step == "models" or step.startswith("lint:"):
        return git("rev-parse", "HEAD^{tree}").strip()
    if not CODE:
        h = hashlib.sha256()
        if (ROOT / "Verification/System").is_dir():
            build = runpy.run_path(str(ROOT / "Tools/build-evidence.py"))
            h.update(build["digest"](build["toolchain"]()).encode())
            h.update(build["digest"](build["dependencies"]()).encode())
        for line in git("ls-tree", "-r", "-z", "HEAD").split("\0"):
            if not line:
                continue
            meta, path = line.split("\t", 1)
            if path.endswith(".md") or path.startswith((".github/", "macports/")):
                continue
            if path.endswith(".swift") and meta.startswith("100"):   # a file: vendor/GRDB.swift is a submodule
                meta = meta.split()[0] + " " + hashlib.sha256(uncommented((ROOT / path).read_text()).encode()).hexdigest()
            h.update(f"{meta}\t{path}\0".encode())
        CODE.append("code-" + h.hexdigest()[:40])
    return CODE[0]


CODE = []


def weakened():
    return sorted(k for k, v in os.environ.items() if v and WEAKENING.match(k))


def evidence(step, log):
    """Why a step that exited 0 does not count, or None."""
    text = Path(log).read_text(errors="replace")
    if re.search(r"^== \d+\. .*: skipped|build the oracle", text, re.M):
        return "part of it was skipped"
    for name in HANDOFF_TESTS.get(step, ()):
        if name + "() passed" not in text:
            return f"missing {name}"
    if step == "dependency:contracts":
        for dep in CONTRACT_PINS:
            if f"{dep} {git('rev-parse', 'HEAD:vendor/' + dep).strip()}" not in text.splitlines():
                return f"missing pinned {dep} contract"
        for test in CONTRACT_TESTS:
            if test + "() passed" not in text:
                return f"missing {test} contract"
    if step == "app:sandbox" and not re.search(
            r"^Linked Serein: 7 policies, (?:[7-9]|[1-9]\d+) verified entry points, sha256 [a-f0-9]{64}$", text, re.M):
        return "missing linked Serein policy comparison"
    if step == "app:sandbox" and not {TYPED_EVIDENCE, "Optimized transitions matched 15780 Lean cases",
                                       "Linked transitions: 4 decisions, 8 matched entry points"} <= set(text.splitlines()):
        return "missing linked transition comparison"
    if step == "app:sandbox" and not {ISA_EVIDENCE, ISA_CONTROL} <= set(text.splitlines()):
        return "missing independent ARM64 proof or control"
    if step == "app:sandbox" and not set(ISA_OBLIGATIONS) <= set(text.splitlines()):
        return "missing symbolic timer, frame or hardware comparison"
    if step.startswith(("test:", "lean:")) and step != "lean:runners" and not re.search(r"Test run with [1-9]\d* tests?|Executed [1-9]\d* tests", text):
        return "no test ran"
    if step == "lean:system":
        if not re.search(r"^Checked 120 inputs and detected all [1-9]\d* single-operator mutations$", text, re.M):
            return "missing generated Swift decision checks"
        if "Desktop decisions timer=180 request=24 edit=384 deletion=320 identity=144 revision=8" not in text:
            return "missing pinned Desktop decision comparison"
        for leaf in POLICY_LEAVES:
            if not re.search(rf"^{leaf} matched [1-9]\d* audited arm64 instructions in SwiftPM release object$", text, re.M):
                return f"missing arm64 {leaf} object comparison"
        if SCENARIOS not in text.splitlines():
            return "missing Desktop scenarios"
        if AUTHORITY not in text.splitlines():
            return "missing Desktop authority histories"
        if "Desktop merge matched 512 group and 512 contact cases across 16 incoming records" not in text.splitlines():
            return "missing Desktop storage merge"
        for name in SCENARIO_TESTS:
            if name + "() passed" not in text:
                return f"missing {name}"
        if HISTORIES not in text.splitlines() or BINDINGS not in text.splitlines():
            return "missing binding or randomized history evidence"
        if HANDOFFS not in text.splitlines():
            return "missing transport and retirement binding evidence"
        if EXTRACTION not in text.splitlines():
            return "missing SwiftSyntax extraction evidence"
        if ADAPTERS not in text.splitlines():
            return "missing handwritten adapter evidence"
        for check in BOUNDARIES:
            if check not in text.splitlines():
                return f"missing comparison: {check}"
    if step == "lean:codecs":
        for leaf in ("frameCapacity", "fitsCount"):
            if not re.search(rf"^{leaf} matched [1-9]\d* audited arm64 instructions in SwiftPM release object$", text, re.M):
                return f"missing arm64 {leaf} object comparison"
    return None


def described():
    tree, dirt = state()
    if dirt:
        return "uncommitted: " + ", ".join(d.strip() for d in dirt[:3]) + (" …" if len(dirt) > 3 else "")
    return tree


def record(step, log, before):
    now = described()
    tree = state()[0]
    why = None
    if weakened():
        why = "set: " + ", ".join(weakened())
    elif before != tree:
        why = before if before.startswith("uncommitted") else "the checkout changed while it ran"
    elif now != tree:
        why = now
    else:
        why = evidence(step, log)
    if why:
        print(f"not counted for a release ({why})")
        return
    path = RECORDS / key(step) / f"{step}.json"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps({"step": step, "key": key(step), "tree": tree, "commit": git("rev-parse", "HEAD").strip(), "at": int(time.time()),
                                "log": hashlib.sha256(Path(log).read_bytes()).hexdigest()}, indent=1) + "\n")


def forget(step):
    """A step that failed no longer counts as passed."""
    if not state()[1]:
        (RECORDS / key(step) / f"{step}.json").unlink(missing_ok=True)


def read_record(path):
    try:
        r = json.loads(path.read_text())
    except (OSError, ValueError):
        return None
    return r if isinstance(r, dict) and r.get("key") == path.parent.name and r.get("step") == path.stem else None


def passed(step):
    return read_record(RECORDS / key(step) / f"{step}.json") is not None


def report():
    """Use only the gate's code-keyed records. Old development logs are not evidence."""
    tree, dirt = state()
    release = qa_steps("--release")
    scripts_by_model = scripts()
    problems, summary = check_models()
    rows, _ = assumptions(scripts_by_model, sources_and_tests()[1])
    records = {}
    for step in release:
        record = None if dirt else read_record(RECORDS / key(step) / f"{step}.json")
        if record:
            records[step] = record
    missing = [step for step in release if step not in records]
    models = {}
    for name, paths in sorted(scripts_by_model.items()):
        step = "lean:" + paths[0].stem.removeprefix("verify-")
        audit = ROOT / "Verification" / name / "audit-expected.txt"
        checks = [line.split(" depends on axioms: ")[0] for line in audit.read_text().splitlines()
                  if " depends on axioms: " in line] if audit.is_file() else []
        models[name] = {
            "step": step, "scope": f"Verification/{name}/README.md",
            "audited_statements": checks, "model_and_swift_recorded": step in records,
            "obligations": [row["id"] for row in rows if row["model"] == name],
        }
    details = {}
    if "System" in models:
        base = ROOT / "Packages/SignalCore/Sources"
        generated = {}
        for path in ["PolicyCore/VerifiedPolicy.generated.swift", "SignalCore/Messaging/Transitions.generated.swift"]:
            generated[path] = re.findall(r"public static func (\w+)\(", (base / path).read_text())
        docs = [json.loads((ROOT / f"Verification/System/{name}.json").read_text())
                for name in ("desktop-decisions", "desktop-scenarios", "desktop-authority", "storage-merge")]
        cases = {k: len(v) for doc in docs[:3] for k, v in doc.items() if isinstance(v, list) and k != "schedules"}
        delivery = json.loads((ROOT / "Verification/System/desktop-delivery.json").read_text())
        if delivery["commit"] != docs[0]["commit"] or delivery["tag"] != docs[0]["tag"]:
            raise ValueError("Desktop delivery pin mismatch")
        cases["delivery"] = len(delivery["delivery"])
        acks = json.loads((ROOT / "Verification/System/desktop-acknowledgements.json").read_text())
        if (acks["commit"], acks["tag"]) != (docs[0]["commit"], docs[0]["tag"]):
            raise ValueError("Desktop acknowledgement pin mismatch")
        cases["acknowledgements"] = sum(len(h["trace"]) for h in acks["acknowledgements"])
        linked = json.loads((ROOT / "Verification/System/desktop-linked-sync.json").read_text())
        if (linked["commit"], linked["tag"]) != (docs[0]["commit"], docs[0]["tag"]):
            raise ValueError("Desktop linked sync pin mismatch")
        cases["linkedSync"] = sum(len(replica["trace"]) for schedule in linked["linkedSync"] for replica in schedule)
        schedules = docs[1]["schedules"]
        details = {
            "generated": generated,
            "desktop": {"tag": docs[0]["tag"], "commit": docs[0]["commit"], "cases": cases,
                        "merge_cases": 1024, "schedules": len(schedules), "random_histories": 2048,
                        "random_replica_checks": 147456,
                        "replica_checks": sum(len(s["states"]) for trace in schedules for s in trace)},
            "dependencies": {dep: git("rev-parse", ":vendor/" + dep).strip() for dep in CONTRACT_PINS},
            "linked_check": {"step": "app:sandbox", "policies": POLICY_LEAVES,
                             "recorded": "app:sandbox" in records},
        }
    remaining = [r for r in rows if r.get("disposition", "assumption") == "assumption"]
    return {
        **details, "schema": 2, "commit": git("rev-parse", "HEAD").strip(), "tree": tree, "clean": not dirt,
        "release_ready": bool(release) and not (dirt or missing or problems),
        "inventory": summary, "inventory_errors": problems, "models": models,
        "records": records, "missing_steps": missing, "assumptions": remaining,
        "checked_obligations": [row for row in rows if row not in remaining],
        "assumptions_without_test": [row["id"] for row in remaining if row["test"] is None],
        "implementation_refinement": "not established", "machine_code_verification": "not established",
        "object_checks": {
            **{f"PolicyCore.VerifiedPolicy.{leaf}": {
                "scope": "Darwin arm64 SwiftPM release object, Boolean leaf under modeled instruction semantics",
                "statement": "SereinSystem.Interleaving.Arm64.leaves", "step": "lean:system",
                "recorded": "lean:system" in records,
            } for leaf in POLICY_LEAVES if "System" in models},
            "CodecCore.fitsCount": {
                "scope": "Darwin arm64 SwiftPM release object, signed count and limit check",
                "statement": "Codecs.Arm64.count_leaf", "step": "lean:codecs",
                "recorded": "lean:codecs" in records,
            },
            "CodecCore.frameCapacity": {
                "scope": "Darwin arm64 SwiftPM release object, isolated leaf under modeled instruction semantics",
                "statement": "Codecs.Arm64.leaf_correct", "step": "lean:codecs",
                "recorded": "lean:codecs" in records,
            }
        } if "Codecs" in models else {},
    }


def gate():
    tree, dirt = state()
    problems = [f"not committed: {d.strip()}" for d in dirt]
    problems += check_models()[0]
    steps = qa_steps("--release")
    if not steps:
        problems.append("Tools/qa.sh lists no release steps")
    missing = [] if dirt else [s for s in steps if not passed(s)]
    if missing:
        problems.append(f"{len(missing)} of {len(steps)} QA steps have not passed on this commit: {' '.join(missing)}")
        problems += stale(tree)
    if problems:
        print("release QA: REFUSED", file=sys.stderr)
        for p in problems:
            print(f"  {p}", file=sys.stderr)
        print("Run Tools/qa.sh --for-release on a clean checkout of the release commit (it skips what has passed on it).", file=sys.stderr)
        return 1
    print(f"release QA: ok, {len(steps)} steps on tree {tree[:12]} ({git('rev-parse', '--short', 'HEAD').strip()})")
    return 0


def stale(tree):
    """What changed since the last tree with a passing record, by model."""
    last = max(((r.get("at", 0), r.get("tree", "")) for r in map(read_record, RECORDS.glob("*/*.json")) if r and r.get("tree") != tree), default=None)
    if not last or subprocess.run(["git", "-C", str(ROOT), "cat-file", "-e", last[1]], capture_output=True).returncode:
        return []
    rows = coverage()[2]
    out = {}
    for f in git("diff", "--name-only", last[1], tree).splitlines():
        if f in rows and rows[f][0] == "model":
            for s in rows[f][1].split():
                out.setdefault(s, []).append(Path(f).name)
        elif f.startswith("Verification/") and f.count("/") > 1:
            out.setdefault(f.split("/")[1], []).append("/".join(f.split("/")[2:]))
    return [f"stale since the last QA: {s} ({', '.join(sorted(set(v))[:4])}{' …' if len(set(v)) > 4 else ''})" for s, v in sorted(out.items())]


def main(args):
    if args == ["report"]:
        data = report()
        print(json.dumps(data, indent=2, sort_keys=True))
        return 1 if data["inventory_errors"] else 0
    if args == ["models"]:
        problems, summary = check_models()
        for p in problems:
            print(f"error: {p}")
        print(f"models: {len(problems)} problems" if problems else f"models: ok ({summary})")
        return 1 if problems else 0
    if len(args) == 2 and args[0] == "suggest":
        print(" ".join(Uses(*sources_and_tests()).by(args[1])[:4]) or "none")
        return 0
    if args == ["state"]:
        print(described())
        return 0
    if len(args) == 4 and args[0] == "record":
        record(*args[1:])
        return 0
    if len(args) == 2 and args[0] == "forget":
        forget(args[1])
        return 0
    if len(args) == 2 and args[0] == "passed":
        return 0 if not state()[1] and passed(args[1]) else 1
    if args == ["gate"]:
        return gate()
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
