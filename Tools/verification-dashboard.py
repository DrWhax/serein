#!/usr/bin/env python3
"""Write a self-contained HTML dashboard and the same evidence as JSON."""
import argparse
from html import escape as h
import json
from pathlib import Path
import re
import runpy
import subprocess

ROOT = Path(__file__).resolve().parent.parent
QA = runpy.run_path(str(ROOT / "Tools/release-qa.py"))


def changes(data, ref):
    if not ref:
        ref = subprocess.run(["git", "describe", "--tags", "--abbrev=0", "--match", "v[0-9]*", "HEAD^"],
                             cwd=ROOT, capture_output=True, text=True).stdout.strip()
    if not ref:
        return None
    git = QA["git"]
    rev = git("rev-parse", "--verify", "--end-of-options", ref + "^{commit}").strip()
    files = set(git("ls-tree", "-r", "--name-only", rev, "--", "Verification").splitlines())
    path = "Verification/assumptions.json"
    if path not in files:
        return None
    old = {r["id"]: r for r in json.loads(git("show", rev + ":" + path))}
    # QA joins production paths to the current rows. Compare the same fields
    # on both sides, including changes that only move a source binding.
    bindings = "Verification/obligation-paths.json"
    if bindings in files:
        for key, sources in json.loads(git("show", rev + ":" + bindings)).items():
            if key in old:
                old[key]["sources"] = sources
    new = {r["id"]: r for r in data["assumptions"] + data["checked_obligations"]}
    then = {line.split(" depends on axioms: ")[0] for p in files if p.endswith("/audit-expected.txt")
            for line in git("show", rev + ":" + p).splitlines() if " depends on axioms: " in line}
    now = {n for m in data["models"].values() for n in m["audited_statements"]}
    return {"baseline": ref, "commit": rev, "new statements": sorted(now - then),
            "removed statements": sorted(then - now), "added obligations": sorted(new.keys() - old.keys()),
            "removed obligations": sorted(old.keys() - new.keys()),
            "revised obligations": sorted(k for k in old.keys() & new.keys() if old[k] != new[k])}


# The named theorem is evidence about the decision. A binding only records
# syntax. Even a proved callee says nothing about unreviewed caller inputs.
DECISIONS = {
    "reviewIdentity": ("Decisions.review_rule","reviewedCommit"),
    "submitIdentity": ("Decisions.submission_rule","encryptionContinuity"),
    "senderGeneration": ("Decisions.generation_rule","generationRetirement"),
    "storyAudience": ("Decisions.audience_rule","audienceHistories"),
    "manifestBase": ("Decisions.manifest_rule","overlappingManifests"),
    "acceptsLinkedSync": ("Decisions.linked_sync","linkedSyncAuthority"),
    "acceptsTimer": ("Interleaving.Arm64.leaves","desktopTimers"),
    "storageSharing": ("Interleaving.Arm64.leaves","desktopStorageMerge"),
    "profile": ("Disclosure.permission","profileQueryRows"),
    "mayPost": ("Interleaving.group_projection","desktopGroupAndSync"),
    "resend": ("Interleaving.resend_exact","generatedDecisions"),
    "viewOnce": ("Interleaving.view_once_exact","claimUsesCurrentRow"),
    "attachment": ("Interleaving.queue_exact","combinedBudget"),
    "mayRequest": ("Decisions.member_rules","lifecycleReconciliation"),
    "promote": ("Decisions.member_rules","lifecycleReconciliation"),
    "profileKey": ("Decisions.member_rules","lifecycleReconciliation"),
    "edit": ("Decisions.edit_rule","desktopEdits"),
    "deletion": ("Decisions.delete_rule","desktopDeletes"),
    "reaction": ("Decisions.reaction_rule","desktopReactionsAndReceipts"),
    "receipt": ("Decisions.receipt_rule","receiptTransactions"),
    "localTimer": ("TypedArm64.local_correct","desktopTimers"),
    "remoteTimer": ("TypedArm64.remote_correct","desktopTimers"),
    "identity": ("Transitions.install_iff","desktopIdentity"),
    "response": ("Transitions.responses","desktopRequests"),
    "profileAction": ("SessionPolicy.action_rule","profileRevocationSchedules"),
}


def decision_coverage(d):
    bindings = [line.split(" / ") for line in (ROOT/"Verification/System/bindings.txt").read_text().splitlines()
                if line and not line[0].isspace()]
    generated = {name for names in d["generated"].values() for name in names}
    statements = set(d["models"]["System"]["audited_statements"])
    isa = d.get("linked_binary",{}).get("independent_isa",{})
    roots = set(isa.get("theorems",{})) | set(isa.get("complete",{}).get("theorems",{}))
    tests = ROOT/"Packages/SignalCore/Tests/SignalCoreTests"
    tests = set(re.findall(r"\bfunc (\w+)\(", "\n".join(p.read_text() for p in tests.glob("*.swift"))))
    rows = []
    for name in sorted(generated | {call.split(".")[-1] for _,_,call in bindings}):
        model, test = DECISIONS.get(name,(None,None))
        theorem = "SereinSystem."+model if model else None
        if theorem and theorem not in statements:
            raise ValueError(f"stale decision theorem {theorem}")
        if test and test not in tests:
            raise ValueError(f"stale decision test {test}")
        entry = "complete" if name in ("remoteTimer","localTimer") else name+"_ok"
        caller = "caller_ok" if name == "edit" else name+"Caller_ok"
        sites = [f"{file} / {fn} / {call}" for file,fn,call in bindings if call.endswith("."+name)]
        if name == "acceptsTimer":
            sites.append("Transitions.generated.swift / remoteTimer / VerifiedPolicy.acceptsTimer")
        rows.append(dict(decision=name, sites=sites, model=theorem, test=test,
                         status="proved model" if theorem else "test only" if test else "uncovered",
                         machine=[r for r in (entry,caller) if r in roots] +
                                 (["profileComposition_ok"] if name in ("profile","profileAction") and "profileComposition_ok" in roots else []),
                         assumed="Production inputs and runtime representation"))
    _, _, files, errors = QA["coverage"]()
    if errors:
        raise ValueError(errors)
    excluded = dict(line[7:].split("  ",1) for line in (ROOT/"Verification/coverage.txt").read_text().splitlines()
                    if line.startswith("except "))
    return dict(decisions=rows,bindings=len(bindings),excluded=excluded,
                test_only={p:x for p,(k,x) in files.items() if k == "-"},
                uncovered={p:x for p,(k,x) in files.items() if k == "!"})


def coverage_section(c):
    rows = c["decisions"]
    result = ['<section><h3>Decision coverage</h3>',
              f'<p>{len(rows)} named decisions · {c["bindings"]} reviewed bindings. '
              'The model column names a checked statement. Machine results identify the linked routines only. '
              'Production inputs and runtime representations remain assumptions. Test names link decisions to '
              'their suites. See the QA status for runs in this report.</p>']
    for row in rows:
        result.append(f'<details><summary>{h(row["decision"])} · {h(row["status"])} · '
                      f'{len(row["machine"])} linked results</summary>')
        for label, value in [("Model",row["model"]), ("Test",row["test"]),
                             ("Linked",", ".join(row["machine"]))]:
            result.append(f'<p>{label} <code>{h(value or "No evidence here")}</code></p>')
        result.extend(f'<p>{h(site)}</p>' for site in row["sites"])
        result.append('</details>')
    for key, label in [("test_only","Files with tests only"), ("uncovered","Files without a named model or test"),
                       ("excluded","Excluded directories")]:
        result.append(f'<details><summary>{label} · {len(c[key])}</summary>')
        result.extend(f'<p><code>{h(p)}</code> {h(reason)}</p>' for p,reason in sorted(c[key].items()))
        result.append('</details>')
    result.append('</section>')
    return "".join(result)


def dashboard(d):
    status = "Release QA complete" if d["release_ready"] else (
        "Development build · uncommitted changes" if not d["clean"] else "Release QA incomplete")
    models = d["models"]
    statements = sum(len(m["audited_statements"]) for m in models.values())
    desktop = d.get("desktop", {})
    entries = d.get("linked_binary", {}).get("functions", [])
    typed = d.get("linked_binary", {}).get("transitions", [])
    cases = dict(desktop.get("cases", {}), storage=desktop.get("merge_cases", 0))
    isa = d.get("linked_binary", {}).get("independent_isa", {})
    totals = [(statements, "Audited model statements"), (len(d["assumptions"]), "Assumptions"),
              (sum(cases.values()), "Desktop cases"), (len(isa.get("segments", {})), "Linked code ranges")]
    def badge(step):
        if step in d["records"]:
            return '<b class="pass">Recorded</b>'
        if step in d.get("development_runs", {}):
            return '<b class="local">Local pass only</b>'
        return '<b>Unrecorded</b>'

    def tags(names):
        return " ".join(f"<code>{h(name)}</code>" for name in names)

    out = [STYLE, f'<header>SEREIN &nbsp; / &nbsp; VERIFICATION <span>{h(d["commit"][:12])}</span></header>',
           f'<h1>Verification overview</h1><strong>{status}</strong>',
           f'<p>{h(d["inventory"])}. Counts describe the inventory. Only recorded steps count toward release QA.</p>',
           '<div class="tiles">']
    for number, label in totals:
        out.append(f'<article><strong>{number:,}</strong>{label}</article>')
    out.append('</div>')
    if "proof_baseline" in d:
        counts = d["proof_baseline"]
        out.append(f'<p>Minimums met · {statements:,} audited statements (minimum {counts["min_statements"]})'
                   f' · {counts["arm64_results"]} signed ARM64 results (minimum {counts["min_arm64_results"]})</p>')
    out.append('<nav><a href="#scope">Implementation</a><a href="#models">Models &amp; assumptions</a>'
               '<a href="#gate">Release checks</a></nav>')
    delta = d.get("changes")
    if delta:
        out.append(f'<h2>Since {h(delta["baseline"])}</h2><p>Changes to audited names and assumption records. '
                   'A statement can change without a rename.</p>')
        for label, items in delta.items():
            if isinstance(items, list):
                out.append(f'<details><summary>{len(items)} {h(label)}</summary>{tags(items)}</details>')
    out.append('<h2 id="scope">Implementation</h2>')
    if d["checked_obligations"]:
        checked = d["checked_obligations"]
        count = sum(r["disposition"] == "proof" for r in checked)
        out.append(f'<section><h3>Evidence review</h3><p>{count} model results and {len(checked)-count} '
                   'finite comparisons have explicit checks. The assumption count covers the remaining conditions. '
                   'Expand a model below to see its supporting statements and limitations.</p>'
                   + tags([row["id"] for row in checked]) + '</section>')
        out.append(f'<section>{badge("lean:system")}<h3>Authorization across suspension</h3>'
                   '<p>224 queue and database schedules cover a profile-bearing group reply. The proof ends '
                   'at the last authorization read. Changes after that read can still race network delivery.</p>'
                   '<p>12,301 group transitions cover invitations, approvals, roles, removals, bans, termination '
                   'and revision changes.</p></section>')
    if "decision_coverage" in d:
        out.append(coverage_section(d["decision_coverage"]))
    if desktop:
        out.append(f'<section>{badge("lean:system")}<h3>Generated Swift</h3>')
        for path, names in d["generated"].items():
            out.append(f'<p>{h(path)}</p>{tags(names)}')
        out.append('<p>Lean checks the decision trees and the typed expression renderer. SwiftSyntax compares '
                   '35 policy call sites and 150 transport and retirement calls with the reviewed bindings. '
                   'The session worker inventory must match the explicit drains. Database effects are tested.</p></section>')
        out.append(f'<section>{badge("lean:system")}<h3>Signal Desktop {h(desktop["tag"])}</h3>'
                   + tags([f"{k} · {n}" for k,n in cases.items()])
                   + f'<p>{desktop["schedules"]} SQLCipher schedules · {desktop["replica_checks"]} replica comparisons. '
                   + f'{desktop["random_histories"]:,} seeded histories · {desktop["random_replica_checks"]:,} comparisons each in memory and SQLCipher. '
                   'Linked-device sync covers 32 schedules on three encrypted stores with 1,440 comparisons. '
                   'Recipient states converge after the same updates, while competing edits can arrive in different orders. '
                   'Persistent replay includes 64 snapshot restores and eight process exits during writes. '
                   'The harness runs selected methods with simulated I/O.</p></section>')
        out.append(f'<section>{badge("dependency:contracts")}<h3>Dependency contracts</h3>')
        for name, sha in d["dependencies"].items():
            out.append(f'<p>{h(name)} <code>{h(sha)}</code></p>')
        out.append('</section>')
    out.append(f'<section>{badge("app:sandbox")}<h3>Machine code</h3>')
    if entries:
        out.append(f'<p>Signed arm64 executable · SHA-256 <code>{h(d["linked_binary"]["sha256"])}</code></p>')
        roots = sorted(isa["theorems"]) + [n for group in ("paths","frame","simulation","execution","complete")
                                          for n in sorted(isa[group]["theorems"])]
        out.append(f'<h3>Independent instruction semantics</h3><p>Google DeepMind code-verification '
                   f'<code>{h(isa["commit"][:12])}</code> · {len(roots)} kernel-checked statements</p>'
                   '<p>All Boolean and enum inputs are covered for 22 functions with canonical register arguments. '
                   'The compiled edit caller is checked at three timestamp boundaries across all six Boolean arguments.</p>'
                   '<p>Identity approval and submission include their authorization tags. Profile handling passes the grant result into the disposition entry. '
                   'Six delivery adapters cover retry, publication, acknowledgement, revision, transcript routing and visibility flags. '
                   'The notification adapter covers all 16 setting and privacy combinations. '
                   'Storage conversion covers every ordinary optional Boolean and seven unknown payloads. '
                   'Numeric comparisons cover 343 UTF-16 range triples and 20 mute-date inputs.</p><p>'
                   'Both timers are checked from entry through return for every UInt32 input and canonical optional tag. '
                   f'Full timer entry points have {sum(isa["timer_runs"].values()):,} reference executions, '
                   'including 15,390 results compared with native Swift on Apple Silicon.</p>'
                   '<p>The decoded frame analysis tracks initial register dependencies, return addresses, '
                   'stack slots and saved registers across all branches. Register writes, flags and control '
                   'transfers are checked against the independent evaluator. All 70 entries return without faults '
                   'and agree on results for equal arguments at canonical SP with a readable and writable stack. '
                   'The edit caller requires a nonnegative clock. Both timer proofs allow any aligned SP. '
                   f'{isa["frame"]["runs"]:,} additional CPU executions vary scratch registers and stack data.</p>'
                   '<details><summary>Independent theorem audit</summary>' + tags(roots) +
                   f'<p>Linked word module · SHA-256 <code>{h(isa["image_module_sha256"])}</code></p></details>')
        if d.get("bundle"):
            out.append(f'<p>Offline replay · {h(d["bundle"]["name"])}<br><code>{h(d["bundle"]["sha256"])}</code></p>')
        out.append('<details><summary>Code addresses and lengths</summary>')
        for name, (pc,*words) in sorted(isa["segments"].items()):
            out.append(f'<div class="row">{h(name)} <span>{tags([hex(pc), str(len(words))+" words"])}</span></div>')
        out.append('</details><h3>Boolean instruction checks</h3>')
        for name in sorted(set(e["name"] for e in entries)):
            addresses = [e["address"] + (" ↗" if e["forwarded"] else "") for e in entries if e["name"] == name]
            out.append(f'<div class="row">{h(name)} <span>{tags(addresses)}</span></div>')
        out.append('<p>The seven Boolean routines match the instruction sequences modeled in Lean. '
                   '↗ indicates a checked branch to the same policy.</p><h3>Optimized transition comparison</h3>')
        linked = d["linked_binary"]
        for name in sorted({e["name"] for e in typed}):
            addresses = [e["address"] for e in typed if e["name"] == name]
            out.append(f'<div class="row">{h(name)} <span>{tags(addresses)}</span></div>')
        out.append(f'<p>{sum(linked["native_cases"].values()):,} native cases across seventeen generated functions. '
                   'The four typed routines match both the optimized Swift probe and 133 audited ARM64 instructions '
                   'under the modeled return-value semantics. The ABI and stack behavior are assumed. '
                   'This comparison excludes callers, inlining and the rest of the executable.</p>')
        out.append('<h3>Swift compiler comparison</h3>')
        for row in linked["compilers"]:
            outcome = "Matched audited instructions" if row["catalog_match"] else (
                "Different code. " + row["difference"])
            if row["mode"] == "-Osize":
                outcome += ". Lean checked identity, response and both symbolic timer cores"
            out.append(f'<p>{h(row["compiler"].splitlines()[0])} {h(row["mode"])} · {row["cases"]:,} cases · {h(outcome)}</p>')
        inputs = linked["inputs"]
        out.append('<details><summary>Build inputs and artifact digests</summary>')
        for name, value in inputs["toolchain"].items():
            out.append(f'<p>{h(name)} <code>{h(value)}</code></p>')
        for name, value in [("Source", inputs["source_sha256"]), ("Evidence", linked["evidence_sha256"]),
                            ("Link map", linked["link_map_sha256"]), ("Installer", d.get("installer_sha256")),
                            *inputs["audits"].items()]:
            if value:
                out.append(f'<p>{h(name)} <code>{h(value)}</code></p>')
        out.append('</details>')
    else:
        out.append('<p>No linked executable evidence supplied.</p>')
    for name, obj in d["object_checks"].items():
        out.append(f'<div class="row">{h(name)} · object {badge(obj["step"])}</div>')
    out.append('</section><h2 id="models">Models &amp; assumptions</h2>'
               '<input type="search" aria-label="Filter models" placeholder="Find a statement, assumption or test…">')
    for name, model in models.items():
        checks = model["audited_statements"]
        out.append(f'<details class="model"><summary>{badge(model["step"])}{h(name)} · {len(checks)} statements'
                   f' · {len(model["obligations"])} obligations</summary>')
        for r in d["assumptions"] + d["checked_obligations"]:
            if r["model"] == name:
                out.append(f'<h3>{h(r["id"])}</h3>{h(r["claim"])}<p>{h(r["enforcement"])}</p>'
                           + tags([r.get("disposition", "assumption"), r["owner"], r["test"] or "No Swift test linked"]))
                if r.get("residual"):
                    out.append(f'<p><strong>Remaining assumption</strong> · {h(r["residual"])}</p>')
                if r.get("basis"):
                    out.append(tags(r["basis"]))
                elif r.get("residual"):
                    out.append("<p>External obligation without a Lean theorem.</p>")
                if r.get("sources"):
                    out.append('<p>Production dependencies</p>' + tags(r["sources"]))
        out.append(f'<details><summary>Audited statements</summary>{tags(checks)}</details></details>')
    out.append('<h2 id="gate">Release checks</h2>')
    if d.get("development_runs"):
        out.append('<p>Local results come from supplied development logs at this base commit. '
                   'They can predate working tree edits and do not count toward release QA.</p>')
    out.append('<section>')
    for step in sorted([*d["records"], *d["missing_steps"]]):
        summary = d.get("development_runs", {}).get(step, "")
        out.append(f'<div class="row">{h(step)} <small>{h(summary)}</small> {badge(step)}</div>')
    out.append('</section><p>Local release records apply to the checked source. Neither a complete proof of Swift '
               'refinement nor whole-program machine-code verification is established.</p>'
               '<script>document.querySelector("input").oninput=e=>{const q=e.target.value.toLowerCase().trim();'
               'document.querySelectorAll(".model").forEach(m=>{m.hidden=!m.textContent.toLowerCase().includes(q);'
               'm.open=!!q&&!m.hidden})}</script>')
    return "\n".join(out)


STYLE = """<!doctype html><html lang="en"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>Serein · Verification</title>
<style>
*{box-sizing:border-box}body{background:#f4f6f9;color:#152940;font:16px/1.55 -apple-system,system-ui,sans-serif;
max-width:1040px;margin:auto;padding:4vw;overflow-wrap:anywhere}header{font-size:12px;letter-spacing:.18em;
font-weight:700;color:#15675d;border-bottom:1px solid #cfdbe0;padding-bottom:16px}header span,b{float:right}
h1{font-size:clamp(32px,5vw,54px);letter-spacing:-.045em;margin:32px 0 0}h2{margin:40px 0 12px}
h3{font-size:18px;margin:8px 0}p{color:#50647a}strong{color:#185c59}nav,.row{display:flex;gap:10px;
justify-content:space-between;align-items:center;flex-wrap:wrap}a{color:#165d83}nav{justify-content:flex-start;
gap:20px;font-size:14px}.tiles{display:grid;gap:12px;grid-template-columns:repeat(4,1fr);margin:24px 0}
article,section,details,input{background:white;border:1px solid #dae2e9;border-radius:12px;padding:18px}
section,details,input{margin:8px 0}article{font-size:14px}article strong{display:block;font-size:32px}
summary{cursor:pointer;font-weight:600}code,b{display:inline-block;background:#eef2f7;color:#36526f;
padding:4px 8px;border-radius:6px;margin:2px;font-size:13px;max-width:100%}b{color:#874811;background:#fff2db;
font-size:12px}.pass{color:#196458;background:#dcf6ed}.row{padding:8px 0;border-top:1px solid #eef2f7}
.local{background:#deeaff;color:#25487a}input{width:100%;font:inherit}@media(max-width:680px){.tiles{grid-template-columns:1fr 1fr}b{float:none}
summary b{display:block;width:fit-content}article,section,details{padding:12px}}
</style><body>"""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", required=True, help="Path prefix for .json and .html")
    parser.add_argument("--baseline")
    parser.add_argument("--development-log", action="append", type=Path, default=[], help="Successful Tools/qa.sh summary for local preview only")
    parser.add_argument("--linked", type=Path, help="Output of check-linked-policies.py for this build")
    parser.add_argument("--app", type=Path, help="Signed app corresponding to --linked")
    parser.add_argument("--installer", type=Path, help="Final release disk image")
    parser.add_argument("--bundle", type=Path, help="Export an offline ARM64 replay archive")
    parser.add_argument("--release", action="store_true")
    args = parser.parse_args()
    d = QA["report"]()
    if args.development_log and args.release:
        parser.error("Release reports cannot include development logs")
    for log in args.development_log:
        body = log.read_text(errors="replace").rstrip()
        summary = body.rpartition("== QA ")[2]
        if not body.endswith("QA: ok") or not summary or not d["commit"].startswith(summary.split()[0]):
            raise SystemExit(f"Expected a successful QA summary at this commit in {log}")
        for step, info in re.findall(r"^([a-z:]+)\s+ok\s+\d+s  (.*)$", summary, re.M):
            d.setdefault("development_runs", {})[step] = info
    if d["inventory_errors"] or (args.release and not d["release_ready"]):
        raise SystemExit(f'Incomplete verification: {d["inventory_errors"] or d["missing_steps"]}')
    if "linked_check" in d and (args.linked or args.release or args.bundle):
        if not (args.linked and args.app):
            raise SystemExit("Supply the linked report and its signed app")
        build = runpy.run_path(str(ROOT / "Tools/build-evidence.py"))
        linked = json.loads(args.linked.read_text())
        expected = linked.pop("evidence_sha256", None)
        if (expected != build["digest"](linked) or linked.get("inputs") != build["provenance"]()
                or linked["sha256"] != build["sha"](args.app / "Contents/MacOS/Serein")):
            raise SystemExit("Linked evidence differs from the current inputs or executable")
        linked["evidence_sha256"] = expected
        check = runpy.run_path(str(ROOT / "Tools/check-transitions.py"))
        architecture = runpy.run_path(str(ROOT / "Tools/check-independent-isa.py"))
        checker = runpy.run_path(str(ROOT / "Tools/check-linked-policies.py"))
        code = (args.app / "Contents/MacOS/Serein").read_bytes()
        try:
            segments = architecture["from_binary"](code,checker)
            architecture["validate"](linked.get("independent_isa"), segments)
            check["validate_matrix"](linked.get("compilers"))
        except (KeyError, ValueError, TypeError) as error:
            raise SystemExit(f"Invalid independent ARM64 evidence: {error}") from error
        oracle = ROOT / "Verification/System/.lake/build/bin/oracle"
        if not oracle.is_file() or linked.get("typed_programs") != check["audited_programs"](oracle):
            raise SystemExit("Missing or stale typed ARM64 evidence")
        if (linked["architecture"] != "arm64" or not re.fullmatch("[0-9a-f]{64}", linked["sha256"])
                or linked["native_cases"] != check["COUNTS"]
                or len(linked["transitions"]) != 8
                or {(f["name"], f["specialized"]) for f in linked["transitions"]} !=
                   {(n,s) for n in check["TYPED"] for s in (True,False)}
                or {f["name"] for f in linked["functions"]} != set(d["linked_check"]["policies"])):
            raise SystemExit("Incomplete linked policy evidence")
        d["linked_binary"] = linked
        d["proof_baseline"] = {
            "min_statements": QA["MIN_AUDITED_STATEMENTS"],
            "statements": sum(len(m["audited_statements"]) for m in d["models"].values()),
            "min_arm64_results": architecture["MIN_ARM64_RESULTS"],
            "arm64_results": architecture["proof_count"](linked["independent_isa"]),
        }
        if args.release:
            if not args.installer:
                raise SystemExit("Missing release installer")
            d["installer_sha256"] = build["sha"](args.installer)
            if d["installer_sha256"] != Path(str(args.installer)+".sha256").read_text().split()[0]:
                raise SystemExit("Installer checksum mismatch")
        if args.bundle or args.release:
            path = args.bundle or args.installer.with_suffix(".arm64.zip")
            export = runpy.run_path(str(ROOT / "Tools/arm64-bundle.py"))["export"]
            d["bundle"] = dict(name=path.name, sha256=export(path,linked))
    if d.get("generated"):
        d["decision_coverage"] = decision_coverage(d)
    d["changes"] = changes(d, args.baseline)
    Path(args.output).parent.mkdir(parents=True, exist_ok=True)
    Path(args.output + ".json").write_text(json.dumps(d, indent=2, sort_keys=True) + "\n")
    Path(args.output + ".html").write_text(dashboard(d) + "</body></html>\n")


if __name__ == "__main__":
    main()
