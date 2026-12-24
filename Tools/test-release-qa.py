#!/usr/bin/env python3
"""The release gate's failure paths, on a small repository with one slice: what must be refused is."""
import importlib.util
import json
import os
import runpy
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch

TOOLS = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("release_qa", TOOLS / "release-qa.py")
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)
FILES = {
    "Verification/assumptions.json": json.dumps([
        {"id": "Foo.atomic", "model": "Foo", "owner": "Core", "claim": "One atomic write",
         "enforcement": "Database transaction", "test": "FooConformanceTests"},
        {"id": "Foo.clock", "model": "Foo", "owner": "Core", "claim": "Monotone time",
         "enforcement": "Model input", "test": None},
    ]),
    "QA.md": "`lean:foo`\n",
    "App/SignalSafe/VERSION": "1.0\n",
    ".gitignore": ".build/\ndist/\n",
    "Verification/README.md": "| Foo | `Tools/verify-foo.sh` |\n",
    "Verification/coverage.txt": "folder Packages/Core/Sources\nPackages/Core/Sources/Gate.swift  Foo\nPackages/Core/Sources/Plain.swift  - PlainTests\n"
                                 "Packages/Core/Sources/Start.swift  ! only starts the rest\n",
    "Verification/Foo/lakefile.toml": "name = \"foo\"\n",
    "Verification/Foo/lean-toolchain": "v4\n",
    "Verification/Foo/lake-manifest.json": "{}\n",
    "Verification/Foo/README.md": "Foo\n",
    "Verification/Foo/Main.lean": "import Foo.Model\n",
    "Verification/Foo/Audit.lean": "import Foo\n",
    "Verification/Foo/Foo.lean": "import Foo.Model\nimport Foo.Proofs\n",
    "Verification/Foo/Foo/Model.lean": "def x := 1\n",
    "Verification/Foo/Foo/Proofs.lean": "import Foo.Model\n",
    "Verification/Foo/audit-expected.txt": "t depends on axioms: []\n",
    "Verification/Foo/explore-expected.txt": "p OK\n",
    "Tools/verify-foo.sh": 'dir="$root/Verification/Foo"\nlake build\ndiff audit-expected.txt\noracle explore\nswift test\n',
    "Tools/qa.sh": 'for s in models lean:foo test:core; do echo $s; done\n',
    "Tools/make-installer.sh": '#!/bin/sh\ncd "$(dirname "$0")/.." && mkdir -p dist && echo image > dist/Serein-1.0.dmg\n',
    "Packages/Core/Sources/Gate.swift": "func mayPost() {}\n",
    "Packages/Core/Sources/Plain.swift": "struct PlainThing {}\n",
    "Packages/Core/Sources/Start.swift": "let start = 1\n",
    "Packages/Core/Tests/PlainTests.swift": "PlainThing()\n",
    "Packages/Core/Tests/FooConformanceTests.swift": 'let root = "Verification/Foo"; let available = true\n',
}
LOGS = {"models": "models: ok\n", "lean:foo": "Test run with 1 test passed\n", "test:core": "Test run with 2 tests passed\n"}


class ReleaseQATests(unittest.TestCase):
    def test_candidate_diff_and_unproved_instructions(self):
        bundle = runpy.run_path(str(TOOLS/"arm64-bundle.py"))
        candidate = bundle["candidate"]
        self.assertEqual(bundle["changes"]({"a":[4,1],"b":[8,2],"c":[12,3]},
                                           {"a":[8,1],"b":[8,3],"d":[12,4]}),
                         {"a":"address","b":"words","c":"removed","d":"added"})
        def fail(data,replay,review,baseline):
            review["unsupported"] = [{"entry":"reviewIdentity","word":"0x00000000"}]
            raise ValueError("unsupported")
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp)/"candidate.json"
            with patch.dict(candidate.__globals__,check=fail):
                result = candidate(b"image",output,reason="instruction mismatch")
            self.assertEqual(result["status"],"review required")
            self.assertTrue(result["review_only"])
            self.assertEqual(result["unsupported"][0]["entry"],"reviewIdentity")
            self.assertNotIn("reference",result)
            self.assertEqual(result,json.loads(output.read_text()))

    def test_candidate_cannot_override_signed_failure(self):
        checker = runpy.run_path(str(TOOLS/"check-linked-policies.py"))
        main = checker["main"]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            binary = root/"Contents/MacOS/Serein"
            binary.parent.mkdir(parents=True)
            binary.write_bytes(b"image")
            from unittest.mock import Mock
            review = Mock()
            with patch("sys.argv",["checker",str(root)]), patch.object(subprocess,"run"), \
                    patch.object(runpy,"run_path",return_value={"candidate":review}), \
                    patch.dict(main.__globals__,ROOT=root,verify_linked=Mock(side_effect=ValueError("mismatch"))):
                with self.assertRaisesRegex(ValueError,"mismatch"):
                    main()
            review.assert_called_once()
            self.assertEqual(review.call_args.args[0],b"image")

    def test_production_links_fail_closed(self):
        rows = [{"id":"case"}]
        source = "Packages/SignalCore/Sources/SignalCore/Messaging/MessageReceiver.swift"
        for bad in ({},{"old":[source]}, {"case":[]}, {"case":[source,source]},
                    {"case":["Tools/generate-policy.sh"]},{"case":[source+".missing.swift"]}):
            self.assertTrue(gate.production_paths(rows,bad))
        self.assertFalse(gate.production_paths(rows,{"case":[source]}))
        self.assertEqual(rows[0]["sources"],[source])

    def test_audit_inventory_enforces_distinct_roots_and_axioms(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "audit-expected.txt"
            lines = [f"Test.t{i} depends on axioms: [propext]" for i in range(723)]
            def errors(rows):
                path.write_text("\n".join(rows) + "\n")
                return "\n".join(gate.audit_inventory([path]))
            self.assertEqual(errors(lines), "")
            self.assertEqual(errors(lines + ["Test.more depends on axioms: []"]), "")
            self.assertIn("minimum 723", errors(lines[:-1]))
            duplicate = errors(lines[:-1] + [lines[0]])
            self.assertIn("duplicate audited statement", duplicate)
            self.assertIn("minimum 723", duplicate)
            self.assertIn("unexpected axioms", errors(lines + ["Test.bad depends on axioms: [sorryAx]"]))
            self.assertIn("malformed axiom list", errors(lines + ["Test.bad depends on axioms: missing"]))

    def test_decision_inventory_requires_evidence(self):
        dashboard = runpy.run_path(str(TOOLS/"verification-dashboard.py"))
        build = dashboard["decision_coverage"]
        statements = ["SereinSystem."+model for model,_ in dashboard["DECISIONS"].values()]
        report = dict(generated={"test":["unknownDecision","acceptsTimer"]},
                      models={"System":{"audited_statements":statements}})
        rows = {r["decision"]:r for r in build(report)["decisions"]}
        self.assertEqual(rows["unknownDecision"]["status"],"uncovered")
        self.assertEqual(rows["acceptsLinkedSync"]["status"],"proved model")
        self.assertEqual(rows["remoteTimer"]["machine"],[])
        report["linked_binary"] = {"independent_isa":{"complete":{"theorems":{"complete":[]}}}}
        self.assertEqual(next(r for r in build(report)["decisions"] if r["decision"]=="remoteTimer")["machine"],
                         ["complete"])
        statements.clear()
        with self.assertRaises(ValueError):
            build(report)

    def test_standalone_verifier_checks_archive_before_extraction(self):
        import io, zipfile, hashlib
        unpack = runpy.run_path(str(TOOLS/"verify-release.py"))["unpack"]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name in ("../escape", "Tools/check.py"):
                buf = io.BytesIO()
                with zipfile.ZipFile(buf,"w") as archive:
                    archive.writestr(name,b"test")
                data = buf.getvalue()
                digest = hashlib.sha256(data).hexdigest()
                with self.assertRaises(ValueError):
                    unpack(data,"0"*64,root)
                self.assertEqual(list(root.iterdir()),[])
                if name.startswith(".."):
                    with self.assertRaises(ValueError):
                        unpack(data,digest,root)
                else:
                    unpack(data,digest,root)
                    self.assertEqual((root/name).read_bytes(),b"test")

    def test_incremental_dependency_selection(self):
        isa = runpy.run_path(str(TOOLS/"check-independent-isa.py"))
        code = {k:[i*4, 1] for i,k in enumerate(sorted(isa["ENTRIES"]))}
        old = dict(segments=code,theorems={k:["propext"] for k in isa["ROOTS"]},
                   hardware_sha256=isa["sha"](b"{}"))
        prune = isa["incremental_source"]
        text,reused,timers = prune(old,code,{})
        self.assertEqual(reused,old["theorems"])
        self.assertTrue(timers)
        self.assertNotIn("#eval testTimers",text)
        for key in isa["HANDWRITTEN"]:
            with self.subTest(entry=key):
                changed = dict(code, **{key:[code[key][0],2]})
                text,reused,timers = prune(old,changed,{})
                self.assertEqual(isa["ROOTS"] - reused.keys(), {key + "_ok"})
                self.assertIn(f"theorem {key}_ok ",text)
                self.assertTrue(timers)
        for key,missing in [("shared","receiptCaller_ok"),("editCopy","caller_ok"),
                            ("remoteTimerBody","remote_edges"),("reactionCaller","reactionCaller_ok"),
                            ("reviewIdentityBody","reviewIdentityCaller_ok"),("submitIdentityBody","submitIdentityCaller_ok"),
                            ("profileActionCaller","profileActionCaller_ok"),
                            ("profileActionCaller","profileComposition_ok"),("profileBody","profileComposition_ok")]:
            text,reused,timers = prune(old,dict(code,**{key:[4,2]}),{})
            self.assertIn(f"theorem {missing} ",text)
            self.assertNotIn(missing,reused)
            self.assertIn("identity_ok",reused)
            self.assertEqual(timers,key != "remoteTimerBody")
        self.assertFalse(prune(old,code,{"changed":1})[2])

    def test_replay_manifest_detects_changes(self):
        pack = runpy.run_path(str(TOOLS / "arm64-bundle.py"))
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            file = root / "Proof.lean"
            file.write_text("before")
            manifest = {"Proof.lean":pack["sha"](file.read_bytes())}
            (root/"manifest.json").write_text(json.dumps(manifest))
            self.assertEqual(pack["verify_tree"](root), manifest)
            file.write_text("after")
            with self.assertRaises(ValueError):
                pack["verify_tree"](root)

    def test_timer_coverage_and_native_comparison(self):
        isa = runpy.run_path(str(TOOLS / "check-independent-isa.py"))
        for text in ["", "path lp0 0 Arm64.Instr.nop other", "path lp0 0 #eval 1"]:
            with self.assertRaises(ValueError):
                isa["timer_source"](text)
        for text in ["native query = 0", "native query = 0\nnative query = 1"]:
            with self.assertRaises(ValueError):
                isa["compare_hardware"](text, {"query":"1"})

    def test_independent_isa_requires_complete_proofs_and_timer_runs(self):
        isa = runpy.run_path(str(TOOLS / "check-independent-isa.py"))
        lines = [f"'SereinISA.{name}' depends on axioms: [propext, Classical.choice, Quot.sound]"
                 for name in sorted(isa["ROOTS"])]
        lines += ["timer false 1782", "timer true 32076"]
        self.assertEqual(len(isa["audit"]("\n".join(lines))), 68)
        for bad in [lines[1:], lines[:-1], lines + lines[:1],
                    [lines[0].replace("propext","sorryAx"), *lines[1:]],
                    [lines[0].replace("propext","nativeResult"), *lines[1:]]]:
            with self.assertRaises(ValueError):
                isa["audit"]("\n".join(bad))

    def test_independent_isa_binds_actual_words(self):
        isa = runpy.run_path(str(TOOLS / "check-independent-isa.py"))
        code = {k: [0x10000+n*4, 0xd65f03c0] for n,k in enumerate(sorted(isa["ENTRIES"]))}
        evidence = dict(commit=isa["PIN"]["commit"], segments=code,
                        hardware_sha256="1"*64,
                        execution=dict(theorems={k:["propext"] for k in isa["EXEC_ROOTS"]},
                                       source_sha256=isa["sha"](isa["EXECUTION"].read_bytes())),
                        simulation=dict(theorems={k:["propext"] for k in isa["SIM_ROOTS"]},
                                        source_sha256=isa["sha"](isa["SIMULATION"].read_bytes())),
                        complete=dict(theorems={k:["propext"] for k in isa["COMPLETE_ROOTS"]},
                                      source_sha256=isa["sha"](isa["COMPLETE"].read_bytes())),
                        frame=dict(theorems={k:["propext"] for k in isa["FRAME_ROOTS"]},runs=4480,
                                   source_sha256=isa["sha"](isa["FRAMES"].read_bytes())),
                        paths=dict(theorems={k:["propext"] for k in isa["PATH_ROOTS"]},
                                   source_sha256=isa["sha"](isa["PATHS"].read_bytes()),
                                   generator_sha256=isa["sha"](isa["GENERATOR"].read_bytes()), regenerated_sha256="2"*64),
                        manifest_sha256=isa["sha"](isa["LOCK"].read_bytes()),
                        proof_sha256=isa["sha"](isa["PROOF"].read_bytes()),
                        image_module_sha256=isa["sha"](isa["source"](code).encode()),
                        theorems={k:["propext"] for k in isa["ROOTS"]}, timer_runs=isa["COUNTS"])
        isa["validate"](evidence, code)
        self.assertEqual(isa["proof_count"](evidence), 121)
        # A future reduction in the declared root list must also fail when
        # its report matches that shorter list exactly.
        reduced = dict(evidence, theorems=dict(evidence["theorems"]))
        removed, _ = reduced["theorems"].popitem()
        with patch.dict(isa["validate"].__globals__, ROOTS=isa["ROOTS"] - {removed}):
            with self.assertRaisesRegex(ValueError, "120 signed ARM64 results, minimum 121"):
                isa["validate"](reduced, code)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)/"cache.json"
            isa["save_cache"](path,"one",evidence)
            self.assertEqual(isa["load_cache"](path,"one"),evidence)
            self.assertEqual(isa["load_cache"](path,"two"),{})
            path.write_text(path.read_text().replace("propext","sorryAx"))
            self.assertEqual(isa["load_cache"](path,"one"),{})
        for changed in [dict(evidence,commit="old"), dict(evidence, timer_runs={}), dict(evidence, frame={}),
                        dict(evidence, paths={}), dict(evidence, complete={}), dict(evidence, simulation={}),
                        dict(evidence, execution={}),
                        dict(evidence, hardware_sha256=""),
                        dict(evidence, theorems={}), dict(evidence, proof_sha256="old")]:
            with self.assertRaises(ValueError):
                isa["validate"](changed,code)
        with self.assertRaises(ValueError):
            isa["validate"](evidence, dict(code, shared=[0x10000, 0]))
        with self.assertRaises(ValueError):
            isa["source"](dict(code, response=[0, "untrusted text"]))

    def test_reviewed_obligations_require_evidence(self):
        row = dict(disposition="proof", basis=["t"], residual=None, test=None)
        self.assertIsNone(gate.validate_basis(row, {"t"}))
        for changes in (dict(basis=[]), dict(basis=["absent"]), dict(basis=["t","t"]),
                        dict(disposition="comparison"), dict(disposition="assumption"),
                        dict(residual="pending")):
            self.assertIsNotNone(gate.validate_basis(dict(row, **changes), {"t"}))
        self.assertIsNone(gate.validate_basis(dict(row, disposition="assumption", residual="clock"), {"t"}))

    def test_typed_word_audit_preserves_branch_kind(self):
        check = runpy.run_path(str(TOOLS / "check-transitions.py"))["check_audited"]
        actual = {b"x": ([42, (37, "acceptsTimer")], {"name":"timer", "specialized":True})}
        check({"timer.body":[42,0x94000000]}, actual)
        for bad in ({}, {"timer.body":[43,0x94000000]}, {"timer.body":[42,0x14000000]}):
            with self.assertRaises(ValueError):
                check(bad, actual)

    def test_client_interoperability(self):
        script = runpy.run_path(str(TOOLS/"libsignal-drift.py"))
        self.assertEqual(script["pending"](["0.9.1","0.10.0","0.10.0","0.11.0-beta.1","0.10.2"],"0.9.1"),
                         ["0.10.0","0.10.2"])
        self.assertEqual(script["changed"]({"a":[1,2],"b":True,"c":None},{"a":[2,1],"b":1,"d":None}),
                         ["a","b","c","d"])
        with self.assertRaises(ValueError):
            script["version"]("latest")

    def test_drift_reports_reordered_or_missing_cases(self):
        drift = runpy.run_path(str(TOOLS/"desktop-drift.py"))
        self.assertEqual(drift["pending"](["v8.39.1","v8.40.0-beta.1","v8.41.0","v8.39.2","v8.40.0"],"v8.39.1"),
                         ["v8.39.2","v8.40.0","v8.41.0"])
        detail = drift["diff"]({"a":[None]}, {"a":[]}, examples=True)
        self.assertEqual(detail["a"],dict(count=1,first_index=0,pinned=None,candidate={"missing":True}))
        compare = runpy.run_path(str(TOOLS / "desktop-drift.py"))["diff"]
        wanted = {"timer": [[1], [2]], "identity": [[3]]}
        self.assertEqual(compare(wanted, wanted), {})
        changed = compare(wanted, {"timer": [[2], [1]], "identity": []})
        self.assertEqual(changed["timer"], {"count": 2, "first_index": 0})
        self.assertEqual(changed["identity"]["count"], 1)
        with self.assertRaises(ValueError):
            compare(wanted, {"timer": []})

    def test_linked_transition_comparison_preserves_targets_and_instructions(self):
        compare = runpy.run_path(str(TOOLS / "check-transitions.py"))["compare"]
        original = {b"timer": ([42, (37, "acceptsTimer")], {"address":"0x1"})}
        self.assertEqual(compare(original, original), [{"address":"0x1"}])
        for altered in ({}, {b"timer": ([41,(37,"acceptsTimer")], {})},
                        {b"timer": ([42,(37,"other")], {})}):
            with self.assertRaises(ValueError):
                compare(original, altered)

    def test_handoff_comparisons_must_run(self):
        log = self.root / "summary"
        for step, names in gate.HANDOFF_TESTS.items():
            results = ["Test run with 10 tests passed"] + [name + "() passed" for name in names]
            for name in names:
                log.write_text("\n".join(results).replace(name + "() passed", name + "() skipped"))
                self.assertIn(name, gate.evidence(step, log))
            log.write_text("\n".join(results))
            self.assertIsNone(gate.evidence(step, log))

    def test_system_needs_generated_decision_evidence(self):
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "summary"
            log.write_text("Test run with 6 tests passed\n")
            self.assertIn("generated Swift", gate.evidence("lean:system", log))
            log.write_text(log.read_text() + "Checked 120 inputs and detected all 28 single-operator mutations\n")
            self.assertIn("pinned Desktop", gate.evidence("lean:system", log))
            log.write_text(log.read_text() + "Desktop decisions timer=180 request=24 edit=384 deletion=320 identity=144 revision=8\n")
            for name in gate.POLICY_LEAVES:
                self.assertIn(name, gate.evidence("lean:system", log))
                log.write_text(log.read_text() + f"{name} matched 3 audited arm64 instructions in SwiftPM release object\n")
            self.assertIn("Desktop scenarios", gate.evidence("lean:system", log))
            log.write_text(log.read_text() + gate.SCENARIOS + "\n")
            self.assertIn("authority histories", gate.evidence("lean:system", log))
            log.write_text(log.read_text() + gate.AUTHORITY + "\n")
            self.assertIn("storage merge", gate.evidence("lean:system", log))
            log.write_text(log.read_text() + "Desktop merge matched 512 group and 512 contact cases across 16 incoming records\n")
            for name in gate.SCENARIO_TESTS:
                self.assertIn(name, gate.evidence("lean:system", log))
                log.write_text(log.read_text() + name + "() passed\n")
            self.assertIn("binding", gate.evidence("lean:system", log))
            log.write_text(log.read_text() + gate.HISTORIES + "\n" + gate.BINDINGS + "\n")
            self.assertIn("retirement", gate.evidence("lean:system", log))
            log.write_text(log.read_text() + gate.HANDOFFS + "\n")
            self.assertIn("SwiftSyntax", gate.evidence("lean:system", log))
            log.write_text(log.read_text() + gate.EXTRACTION + "\n")
            self.assertIn("handwritten adapter", gate.evidence("lean:system", log))
            log.write_text(log.read_text() + gate.ADAPTERS + "\n")
            for check in gate.BOUNDARIES:
                self.assertIn(check, gate.evidence("lean:system", log))
                log.write_text(log.read_text() + check + "\n")
            self.assertIsNone(gate.evidence("lean:system", log))

    def test_linked_and_native_evidence(self):
        log = self.root / "summary"
        digest = "b" * 64
        for count in (0, 6, 7, 14):
            log.write_text(f"Linked Serein: 7 policies, {count} verified entry points, sha256 {digest}\n")
            self.assertIsNotNone(gate.evidence("app:sandbox", log))
            log.write_text(log.read_text() + "Optimized transitions matched 15780 Lean cases\n"
                           "Linked transitions: 4 decisions, 8 matched entry points\n")
            self.assertIsNotNone(gate.evidence("app:sandbox", log))
            log.write_text(log.read_text() + gate.TYPED_EVIDENCE + "\n")
            self.assertIsNotNone(gate.evidence("app:sandbox", log))
            log.write_text(log.read_text() + gate.ISA_EVIDENCE + "\n")
            self.assertIsNotNone(gate.evidence("app:sandbox", log))
            log.write_text(log.read_text() + gate.ISA_CONTROL + "\n")
            for line in gate.ISA_OBLIGATIONS:
                self.assertIsNotNone(gate.evidence("app:sandbox", log))
                log.write_text(log.read_text() + line + "\n")
            self.assertEqual(gate.evidence("app:sandbox", log) is None, count >= 7)
        with patch.object(gate, "git", return_value="a" * 40):
            log.write_text("libsignal " + "a"*40 + "\nringrtc " + "c"*40 + "\n")
            self.assertIn("ringrtc", gate.evidence("dependency:contracts", log))
            log.write_text(log.read_text().replace("c"*40, "a"*40))
            for test in gate.CONTRACT_TESTS:
                self.assertIn(test, gate.evidence("dependency:contracts", log))
                log.write_text(log.read_text() + test + "() passed\n")
            self.assertIsNone(gate.evidence("dependency:contracts", log))

    def test_codecs_needs_arm64_evidence(self):
        with tempfile.TemporaryDirectory() as directory:
            log = Path(directory) / "summary"
            log.write_text("Test run with 6 tests passed\n")
            self.assertIsNotNone(gate.evidence("lean:codecs", log))
            log.write_text("frameCapacity matched 7 audited arm64 instructions in SwiftPM release object\n"
                           "Test run with 6 tests passed\n")
            self.assertIn("fitsCount", gate.evidence("lean:codecs", log))
            log.write_text(log.read_text() + "fitsCount matched 4 audited arm64 instructions in SwiftPM release object\n")
            self.assertIsNone(gate.evidence("lean:codecs", log))

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="release-qa-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name) / "repo"
        for name, text in FILES.items():
            self.write(name, text)
        for name in ["release-qa.py", "release-binary.sh", "verification-dashboard.py"]:
            shutil.copy(TOOLS / name, self.root / "Tools" / name)
        for p in (self.root / "Tools").iterdir():
            p.chmod(0o755)
        self.git("init", "-q")
        self.commit()

    def write(self, name, text):
        p = self.root / name
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)

    def git(self, *args):
        return subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false", "-C", str(self.root), *args],
                              check=True, capture_output=True, text=True).stdout.strip()

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", "x")

    def run_tool(self, *args, **env):
        clean = {k: v for k, v in os.environ.items() if not k.startswith(("SEREIN_", "SKIP_")) and k != "UPDATE_EXPECTED"}
        r = subprocess.run([str(self.root / "Tools" / args[0]), *args[1:]], env={**clean, "SEREIN_QA_ROOT": str(self.root), **env},
                           capture_output=True, text=True, timeout=60)
        return r.returncode, r.stdout + r.stderr

    def tool(self, *args, **env):
        return self.run_tool("release-qa.py", *args, **env)

    def record(self, step, log=None, before=None, **env):
        path = self.root / ".build/log"
        path.parent.mkdir(exist_ok=True)
        path.write_text(LOGS[step] if log is None else log)
        before = before or self.tool("state")[1].strip()
        return self.tool("record", step, str(path), before, **env)

    def record_all(self):
        for step in LOGS:
            self.assertEqual(self.record(step), (0, ""))

    def refused(self, *words):
        code, out = self.tool("gate")
        self.assertEqual(code, 1, out)
        for w in words:
            self.assertIn(w, out)

    # The whole way through.

    def test_a_commit_with_every_step_is_released(self):
        self.assertEqual(self.tool("models")[0], 0, self.tool("models")[1])
        self.record_all()
        self.assertEqual(self.tool("gate")[0], 0, self.tool("gate")[1])
        code, out = self.run_tool("release-binary.sh", "v1.0", "--no-upload")
        self.assertEqual(code, 0, out)
        self.assertTrue((self.root / "dist/Serein-1.0.dmg").exists())
        data = json.loads((self.root / "dist/Serein-1.0.verification.json").read_text())
        self.assertTrue(data["release_ready"])
        self.assertEqual(data["commit"], self.git("rev-parse", "HEAD"))
        self.assertEqual(set(data["records"]), set(LOGS))
        self.assertTrue(data["models"]["Foo"]["model_and_swift_recorded"])
        self.assertEqual(data["assumptions_without_test"], ["Foo.clock"])
        self.assertEqual(data["machine_code_verification"], "not established")
        html = (self.root / "dist/Serein-1.0.verification.html").read_text()
        self.assertIn("Foo.clock", html)
        self.assertIn("Release QA complete", html)

    def test_dashboard_compares_production_paths_on_both_sides(self):
        atomic, clock = json.loads(FILES["Verification/assumptions.json"])
        paths = {row["id"]: ["Packages/Core/Sources/Gate.swift"] for row in (atomic, clock)}
        self.write("Verification/obligation-paths.json", json.dumps(paths))
        self.commit()
        data = {"assumptions": [dict(clock, sources=paths["Foo.clock"])],
                "checked_obligations": [dict(atomic, sources=paths["Foo.atomic"])], "models": {}}
        changes = runpy.run_path(str(self.root/"Tools/verification-dashboard.py"))["changes"]
        self.assertEqual(changes(data, "HEAD")["revised obligations"], [])
        data["checked_obligations"][0]["sources"] = ["Packages/Core/Sources/Other.swift"]
        self.assertEqual(changes(data, "HEAD")["revised obligations"], ["Foo.atomic"])
        data["assumptions"][0]["test"] = "FooClockTests"
        self.assertEqual(changes(data, "HEAD")["revised obligations"], ["Foo.atomic", "Foo.clock"])

    def test_dashboard_does_not_promote_development_logs(self):
        log = self.root / ".build/run.log"
        log.parent.mkdir(exist_ok=True)
        log.write_text(f'== QA {self.git("rev-parse", "--short", "HEAD")}\nlean:foo  ok   1s  <check>\nQA: ok\n')
        args = ["verification-dashboard.py", "--output", str(self.root / "dist/check"), "--development-log", str(log)]
        code, out = self.run_tool(*args)
        self.assertEqual(code, 0, out)
        d = json.loads((self.root / "dist/check.json").read_text())
        self.assertFalse(d["release_ready"])
        self.assertFalse(d["records"])
        self.assertEqual(d["development_runs"], {"lean:foo": "<check>"})
        self.assertIn("&lt;check&gt;", (self.root / "dist/check.html").read_text())
        self.assertNotEqual(self.run_tool(*args, "--release")[0], 0)
        log.write_text("== QA deadbeef\nQA: FAILED\n")
        self.assertNotEqual(self.run_tool(*args)[0], 0)

    def test_assumptions_are_checked(self):
        path = "Verification/assumptions.json"
        row = json.loads(FILES[path])[0]
        for value, reason in [
            ([], "no obligations listed"), ([row, row], "duplicate id"),
            ([dict(row, owner="")], "expected nonempty"), ([dict(row, test="MissingTests")], "unknown Swift test"),
            ([dict(row, model="Bar")], "unknown model"), ([dict(row, proved=True)], "expected nonempty"),
        ]:
            with self.subTest(reason=reason):
                self.write(path, json.dumps(value))
                code, out = self.tool("models")
                self.assertEqual(code, 1, out)
                self.assertIn(reason, out)
        self.write(path, "broken")
        self.refused("missing or invalid JSON")

    def test_report_does_not_reuse_records_after_an_assumption_change(self):
        self.record_all()
        path = "Verification/assumptions.json"
        self.write(path, FILES[path].replace("Monotone time", "Fixed time"))
        for clean in (False, True):
            if clean:
                self.commit()
            code, out = self.tool("report")
            self.assertEqual(code, 0, out)
            data = json.loads(out)
            self.assertEqual(data["clean"], clean)
            self.assertFalse(data["release_ready"])
            self.assertFalse(data["records"])
            self.assertFalse(data["models"]["Foo"]["model_and_swift_recorded"])
            self.assertEqual(set(data["missing_steps"]), set(LOGS))

    def test_nothing_is_built_without_qa(self):
        code, out = self.run_tool("release-binary.sh", "v1.0", "--no-upload")
        self.assertNotEqual(code, 0)
        self.assertIn("REFUSED", out)
        self.assertFalse((self.root / "dist").exists())

    # The record.

    def test_every_step_is_needed(self):
        for left_out in LOGS:
            shutil.rmtree(self.root / ".build", ignore_errors=True)
            for step in LOGS:
                if step != left_out:
                    self.record(step)
            self.refused("1 of 3", left_out)

    def test_a_change_after_qa_makes_it_stale_and_names_the_model(self):
        self.record_all()
        self.write("Packages/Core/Sources/Gate.swift", "func mayPost() { }\n")
        self.refused("not committed")
        self.commit()
        self.refused("3 of 3", "stale since the last QA: Foo (Gate.swift)")

    def test_documentation_and_comments_keep_the_records(self):
        self.record_all()
        self.write("QA.md", "`lean:foo` is a step\n")
        self.write("Packages/Core/Sources/Gate.swift", "// Who may post.\nfunc mayPost() {}\n")
        self.commit()
        self.refused("1 of 3 QA steps have not passed on this commit: models\n")   # reads both; a second
        self.record("models")
        self.assertEqual(self.tool("gate")[0], 0, self.tool("gate")[1])

    def test_only_comments_are_not_code(self):
        q = '"' * 3
        same = [("let a = 1\n// old\nlet b = 2", "let a = 1\n    /// new\n// more\nlet b = 2"),
                (f"let s = {q}\n  x\n  {q}\n// old", f"let s = {q}\n  x\n  {q}\n// new"),
                (f"f({q}\n  x\n  {q}, {q}\n  y\n  {q})\n// old", f"f({q}\n  x\n  {q}, {q}\n  y\n  {q})")]
        differ = [("let a = 1 // old", "let a = 2 // old"),
                  (f"let s = {q}\n  // old\n  {q}", f"let s = {q}\n  // new\n  {q}"),          # a string's content
                  (f"f({q}\n  x\n  {q}, {q}\n  // old\n  {q})", f"f({q}\n  x\n  {q}, {q}\n  // new\n  {q})"),
                  ("/*\n// */ let a = 1 /*\n*/", "/*\n*/"),                                     # it ends a comment
                  ("// swift-tools-version:6.2", "// swift-tools-version:6.3")]
        for a, b in same:
            self.assertEqual(gate.uncommented(a), gate.uncommented(b))
        for a, b in differ:
            self.assertNotEqual(gate.uncommented(a), gate.uncommented(b))

    def test_a_changed_model_is_stale(self):
        self.record_all()
        self.write("Verification/Foo/Foo/Model.lean", "def x := 2\n")
        self.commit()
        self.refused("stale since the last QA: Foo (Foo/Model.lean)")

    def test_an_untracked_source_is_refused(self):
        self.record_all()
        self.write("Packages/Core/Sources/New.swift", "let new = 1\n")
        self.refused("not committed: ?? Packages/Core/Sources/New.swift")

    def test_weakened_runs_do_not_count(self):
        for name in ["SKIP_SWIFT", "UPDATE_EXPECTED", "SEREIN_FOO_CASES", "SEREIN_FOO_TRACES", "SEREIN_FOO_ORACLE", "SEREIN_TEST_CALLING_APP"]:
            with self.subTest(name):
                self.assertIn("not counted", self.record("lean:foo", **{name: "1"})[1])
        self.refused("3 of 3")

    def test_a_log_that_shows_too_little_does_not_count(self):
        for step, log in [("lean:foo", "== 5. Swift: skipped\n"), ("lean:foo", "ok\n"), ("lean:foo", "Test run with 0 tests\n"),
                          ("test:core", "Test run with 0 tests\n"), ("test:core", LOGS["test:core"] + "skipped: build the oracle\n")]:
            with self.subTest(log):
                self.assertIn("not counted", self.record(step, log)[1])
        self.refused("3 of 3")

    def test_a_checkout_that_changed_during_the_step_does_not_count(self):
        self.assertIn("changed while it ran", self.record("models", before="0" * 40)[1])
        self.assertIn("not counted", self.record("models", before="uncommitted: M x")[1])
        self.write("QA.md", "`lean:foo` \n")
        self.assertIn("not counted (", self.record("models", before=self.git("rev-parse", "HEAD^{tree}"))[1].replace("for a release ", ""))

    def test_a_later_failure_takes_the_pass_back(self):
        self.record_all()
        self.tool("forget", "lean:foo")
        self.refused("1 of 3", "lean:foo")

    def test_a_record_for_another_tree_or_step_is_not_taken(self):
        self.record_all()
        records = next((self.root / ".build/qa/records").glob("code-*"))
        shutil.copy(records / "test:core.json", records / "lean:foo.json")
        self.refused("lean:foo")
        (records / "test:core.json").write_text("broken")
        self.refused("2 of 3")

    def test_a_submodule_at_another_commit_is_refused(self):
        vendor = self.root / "vendor/GRDB.swift"
        vendor.mkdir(parents=True)
        subprocess.run(["git", "init", "-q", str(vendor)], check=True)
        for name in ["a", "b"]:
            (vendor / name).write_text(name)
            subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false", "-C", str(vendor),
                            "commit", "-q", "--allow-empty", "-m", name], check=True)
        self.commit()
        self.record_all()
        self.assertEqual(self.tool("gate")[0], 0, self.tool("gate")[1])
        subprocess.run(["git", "-C", str(vendor), "checkout", "-q", "HEAD~1"], check=True)
        self.refused("vendor/GRDB.swift is at")

    # The models.

    def test_missing_and_stale_models_are_found(self):
        def gone(name):
            return lambda: (self.root / name).unlink()

        def change(name, old, new):
            return lambda: self.write(name, (self.root / name).read_text().replace(old, new))
        cases = [
            (gone("Verification/Foo/README.md"), "README.md is missing"),
            (gone("Verification/Foo/audit-expected.txt"), "audit-expected.txt is missing"),
            (lambda: self.write("Verification/Foo/explore-expected.txt", ""), "explore-expected.txt is missing or empty"),
            (change("Verification/Foo/audit-expected.txt", "depends", "uses"), "has no theorem"),
            (gone("Tools/verify-foo.sh"), "0 verify scripts"),
            (change("Tools/verify-foo.sh", "/Foo\"", "/Bar\""), "its slice Bar does not exist"),
            (change("Tools/qa.sh", "lean:foo", ""), "not a release step"),
            (change("Verification/README.md", "foo", "bar"), "not in the table"),
            (change("QA.md", "foo", "bar"), "not in QA.md"),
            (change("Tools/verify-foo.sh", "swift test", ""), "does not run Swift"),
            (gone("Packages/Core/Tests/FooConformanceTests.swift"), "no Swift conformance suite"),
            (change("Verification/Foo/Foo.lean", "import Foo.Proofs\n", ""), "Foo/Proofs.lean is imported by nothing"),
            (lambda: (self.root / "Packages/Core/Sources/Gate.swift").rename(self.root / "Packages/Core/Sources/Door.swift"), "Gate.swift is gone: the model or the list is stale"),
            (lambda: self.write("Packages/Core/Sources/New.swift", "let new = 1\n"), "New.swift: no model covers it"),
            (gone("Packages/Core/Sources/Start.swift"), "Start.swift is gone"),
            (change("Verification/coverage.txt", "Gate.swift  Foo", "Gate.swift  Bar"), "no slice Bar"),
            (change("Verification/coverage.txt", "  ! only starts the rest", "  ! "), "nothing said about"),
            (change("Packages/Core/Tests/PlainTests.swift", "PlainThing", "Other"), "PlainTests does not use"),
            (lambda: self.write("Verification/Bar/Bar.lean", "\n"), "no lakefile.toml"),
        ]
        for act, expected in cases:
            with self.subTest(expected):
                act()
                code, out = self.tool("models")
                self.assertEqual(code, 1, out)
                self.assertIn(expected, out)
                self.assertEqual(self.tool("gate")[0], 1)
                self.git("reset", "-q", "--hard")
                self.git("clean", "-qfd")
        self.assertEqual(self.tool("models")[0], 0)


if __name__ == "__main__":
    unittest.main()
