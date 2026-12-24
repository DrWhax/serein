# QA: checking that every test and proof still passes

One command runs everything, one step after another, and prints a table:

```
Tools/qa.sh                          # everything (see the baseline below)
Tools/qa.sh lean:broker test:media   # only these steps
Tools/qa.sh --serial test:core test:app  # run package tests one at a time
Tools/qa.sh --list                   # the steps
```

Each step's full output goes to `.build/qa/<step>.log`. The run exits 1 if any step failed,
and its last line says `QA: ok` or `QA: FAILED`. Run it on an otherwise idle machine: some tests
use the real clock (the audio and video playback engines, the animated-image test).

`--serial` passes `--no-parallel` to SwiftPM in the selected `test:` steps.
It leaves test selection, deadlines and concurrency inside individual tests
unchanged. Use it when the parser and identity timing tests contend with
other suites. Lean slice scripts keep their normal conformance settings.

## 1. What "everything passes" means

**The Lean slices** (`lean:<slice>` = `Tools/verify-<slice>.sh`, fifteen of them; see
[Verification/README.md](Verification/README.md)). Each script runs five steps, and all five must
pass:
1. no `sorry`, `admit`, `axiom` or other escape hatch in the Lean sources;
2. `lake build`: the kernel checks every proof;
3. the audit: the property definitions, a hash of every definition the theorems depend on, the
   theorem statements and their axioms (only `propext`, `Classical.choice`, `Quot.sound`) equal
   `audit-expected.txt`;
4. The random explorer's verdict for each property equals `explore-expected.txt`.
   The broker keeps one deliberately false property, `never-refused`, and the crypto
   slice keeps four limits. CallBoundary now requires `message-to-app-known` to hold.
5. the Swift conformance rig: production runs against the model's oracle.

The inventory requires at least **723 distinct audited Lean statements**.
Duplicate names and axiom lists outside the three permitted axioms fail the
model check. The independent signed-image verifier requires at least **121
ARM64 results** across its entry, path, frame, simulation, execution and
end-to-end proofs. It also checks the exact roots of each module. Instruction
ranges, test cases and repeated executions do not count toward either minimum.
The linked dashboard reports the actual totals alongside both thresholds.

**The models themselves** (`models`, `Tools/release-qa.py models`): none is missing or stale, and
every security-relevant source file is in [Verification/coverage.txt](Verification/coverage.txt).
It takes a second, so run it after any change to a verified file.
`lean:runners` tests the scripts: the release gate and the verify scripts must fail when they
should (`Tools/test-release-qa.py`, `test-verification-runners.py`).

**The package tests** (`test:<package>` = `swift test` in that package). Every test passes, and
no conformance suite is skipped (see the first trap in §3).

**The other checks:**
- `lint:codecs` (`Tools/lint-codecs.sh`): SignalCodecs imports no Apple media frameworks and no
  Foundation, uses no `Unsafe*` APIs outside `CodecCore/Unsafe`, and builds with strict memory
  safety.
- `lint:calling` checks the calling package's Swift sources and verifies strict memory safety
  and warnings as errors in debug and release compiler invocations. It checks that the source
  lint rejects an explicit safety escape and compiles the interop test targets without linking
  the native reference library.
- `calling:staged` checks the signed app built by `app:sandbox`. Two strict Swift peers send generated video of different brightness through a loopback TURN relay, verify the decoded picture in both directions and hang up. The QA host uses the bundle’s XPC signing identifiers and exchanges signaling in memory. Its temporary copy of the calling service has a loopback UDP grant and no microphone entitlement. To check another signed build, run `python3 Tools/check-staged-calling.py /path/to/Serein.app`. The standalone command defaults to `App/SignalSafe/.build/Serein.app`. A team-signed build requires the matching `SIGNALSAFE_SIGN_IDENTITY`.
- `calling:playout` exercises the production PCM renderer in the signed calling sandbox and checks Core Audio’s output state. Run `Tools/check-calling-playout.sh --duplex` to open the microphone too. The probe renders locally muted PCM and checks that both devices stop.
- `Tools/check-calling-playout.sh --echo` measures acoustic echo through the current speaker and microphone. It plays the same quiet signal three times with processing off, on, then off again. The probe keeps microphone samples in memory and reports the reduction in dB. Exit status 77 means the output was muted or there was insufficient signal for a reliable comparison. A valid measurement passes at 3 dB of reduction or more. Use `--echo-route` to inspect the output settings or `--echo-calibration` to check the measurement with synthetic audio.
- `calling:speech` checks two-way decoded speech over direct UDP with each peer originating a call. It synthesizes two different phrases locally with macOS `say`. A private build of RingRTC reads one phrase from a file at its microphone boundary and writes its decoded PCM to a file at its speaker boundary. Serein's Swift Opus encoder and decoder process the other side. The check compares each playout against both phrases. The hardware microphone and speakers stay idle.
- `calling:speech-relay` repeats both calls through a local authenticated coturn server and requires RingRTC to report a relay candidate at both ends of its selected pair. Install coturn's `turnserver` on the test machine or set `SEREIN_TURNSERVER` to an existing executable. The test server binds only to loopback.
- Run `python3 Tools/check-calling-dred.py --weights /path/to/calling-dred_weights-1_6_1-f4aed08a.bin` to test packet-loss recovery with Serein’s optional Signal speech model. The check verifies the model’s SHA-512, synthesizes speech to a file, and drops consecutive 20 ms packets in both directions between Swift and the Opus codec in the pinned RingRTC archive. Add `--fixture /path/to/output` to retain the packets, recovered audio and native PCM reference. The codec test uses local files throughout. With the local SFU binary available, run `python3 Tools/check-calling-speech.py --group --seconds 15 --dred-weights /path/to/model.bin` for file-backed two-way speech through both a Signal group and an administrator-approved call link. It drops pairs of packets in both directions between RingRTC and the SFU and checks the Swift receiver’s DRED recovery count. To exercise XPC asset registration, direct calls in both roles and RTCP under bidirectional audio loss, run `python3 Tools/check-calling-speech.py --dred-weights /path/to/model --seconds 60`. Use `Tools/with-calling-turn.py python3 Tools/check-calling-speech.py --relay --dred-weights /path/to/model` to require relay candidates at both ends.
- `calling:turn-streams` checks two-way audio with only server-reflexive ICE candidates, then deletes a live UDP relay allocation and requires a private call to recover two-way audio. It exercises both ICE roles with a relay-only endpoint and a direct-only peer. For each call direction it also requires decoded VP8-only and VP9-only video through both symmetric and asymmetric relay routes, and tests retransmission with a deliberately dropped video packet on a direct route. It checks TURN over TCP and TLS with coturn. TCP-only runs exercise UDP fallback and two-way speech through the endpoint. TLS runs use a fresh local certificate authority, reject an untrusted chain and a wrong hostname, and exchange encrypted speech with RingRTC in both roles. The RingRTC side uses a UDP relay for the TLS test because the stock binary has its own certificate roots.
- `calling:sfu` tests two-way encrypted group audio, video and device data over UDP, TCP and TLS against the upstream Signal Calling Service. Mixed RingRTC/Swift calls exercise encrypted video retransmission and scalable VP9 camera and screen sharing. Three-client tests exercise independent VP8 subscriptions at 180p, 360p and 720p. Set `SEREIN_TEST_SFU_BINARY` to its `calling_backend` binary. Every listener binds to loopback. Linux uses the SFU's native stream listeners. The upstream macOS packet server supports UDP, so the runner bridges RFC 4571 streams to the real SFU locally. The TLS fixture uses a private, temporary certificate authority. The admission test runs the upstream backend in ad hoc mode, exercises approval, denial, removal and blocking, and checks that pending participants cannot publish media. Its HTTP adapter supplies the development server’s local credentials. The two-recipient chat test uses the mock server pinned in Serein’s lockfile. Set `SIGNAL_DESKTOP_CHECKOUT` to a Signal Desktop checkout at `5dad34ad5ea1a5b6229412e5c8ac0a696ff7532d` when running `Tools/build-mock-server.sh`. The pinned calling backend sets `drop_fragmentable_updates` to `true` and suppresses its endorsement packets, so this run exercises individual delivery. To cover SFU-issued endorsements too, use a second checkout at the same revision and apply `Tools/calling-sfu/deliver-test-endorsements.patch` before building `calling_backend`. Set `SEREIN_TEST_SFU_ENDORSEMENT_BINARY` to that executable. The suite then verifies the SFU’s signed updates in SignalCore, including the token’s exact admitted recipients.
- `CallLinkFrontendTests` checks encrypted titles and admin credentials against Signal’s HTTP frontend with an ephemeral DynamoDB emulator. In a checkout of `signalapp/Signal-Calling-Service` at `8718215e64a7259e88d9731a24491664ed0e0532`, copy Serein’s `Tools/calling-sfu/issue-test-credentials.rs` to `frontend/examples/serein_local_credentials.rs`. Run `cargo +stable build --locked --bin calling_frontend --example serein_local_credentials`. Install `boto3` and `moto[server,dynamodb]` in a test virtual environment. From Serein, run the following with that environment active and `SFU_CHECKOUT` set to the upstream checkout. The test issues its own credentials.

  ```sh
  python3 Tools/with-calling-frontend.py \
    --frontend "$SFU_CHECKOUT/target/debug/calling_frontend" \
    --issuer "$SFU_CHECKOUT/target/debug/examples/serein_local_credentials" \
    swift test --package-path Packages/SignalRingRTC -c release --enable-testable-imports --filter CallLinkFrontendTests
  ```

  To check a solo call, build `calling_backend` as well and add `--backend "$SFU_CHECKOUT/target/debug/calling_backend"` alongside `--frontend`. The Swift backend joins an empty approval-required room as its owner over XPC, establishes ICE, and RingRTC checks that exactly that device was admitted. The test uses simulated audio devices. The upstream frontend requires the local media backend’s signaling listener on `127.0.0.1:8080`.

- To add a native RingRTC participant to a signed Serein QA build, build it with `SEREIN_QA_CALL_PEER=1 Tools/build-app.sh` (a shipping build compiles the test peer out, and `build-app.sh` fails one that still contains it), then run `Tools/stage-call-test-peer.py /path/to/QA/Serein.app` before launching it. This embeds a separate sandboxed XPC service and re-signs that app copy. For a team-signed app, set `SIGNALSAFE_SIGN_IDENTITY` to its signing identity. Join the link in Serein and choose **Start test peer**. Other devices already in the room may belong to the same Signal account. The test picture and voice are delivered to Serein on this Mac. For an approval-required link, use the account that owns it. The peer sends moving color bars and a repeating spoken phrase, uses generated input, and discards incoming audio. **Stop test peer** removes it. For a loopback SFU fixture, supply `--local-sfu-udp-port` and `--local-sfu-tcp-port` with that run’s ports so the peer can reach only the test backend.

- To exercise this through the signed app host with a disposable account, first run `Tools/build-app.sh` with ad-hoc signing and `Tools/build-mock-server.sh`. From the workspace root, activate the Python environment with boto3 and moto, then run the following. The fixture checks an owner’s room and an unrestricted guest link using simulated audio devices. Serein receives the peer’s video and speech. The fixture supplies its own window at the system picker callback and captures it through ScreenCaptureKit. RingRTC checks two patterns in its decoded frames, observes when sharing stops, and confirms that a third window update stays local. This test needs an unlocked graphical session.

  ```sh
  SEREIN_TEST_MOCK_ZK_PARAMS_FILE=Tests/MockServer/.mock-server/certs/zk-params.json \
    python3 Tools/with-calling-frontend.py \
      --frontend "$SFU_CHECKOUT/target/debug/calling_frontend" \
      --backend "$SFU_CHECKOUT/target/debug/calling_backend" \
      python3 Tools/check-call-link-peer.py
  ```

- `python3 Tools/check-calling-speech.py --live-hardware` places a local call through a signed, launchd-hosted `SignalCalling.xpc`. The Swift endpoint opens the default microphone and speaker. RingRTC sends a quiet spoken phrase, reports the microphone RTP it receives, and discards the samples. The host checks playback, mute and hangup. macOS may request microphone permission. As in the existing local video test, the temporary service profile permits same-Mac UDP. The app bundle keeps its production profile.
- `Tools/with-calling-turn.py python3 Tools/check-calling-speech.py --live-hardware --relay` runs the hardware call through coturn. RingRTC must report a relayed local and remote candidate for the selected pair.
- `App/SignalSafe/.build/Serein.app/Contents/MacOS/Serein --check-calling-service` starts the signed production endpoint, queries its audio devices and exits before opening the account. `Tools/check-shipping-calling.py` verifies the signature and checks the bundle and Mach-O files for native RingRTC and WebRTC. The release build also passes the calling service’s linker map to this check.
- `app:sandbox` builds Serein.app, checks the seven linked policies in the signed executable,
  then runs each XPC service under its real Seatbelt profile. Each may do what its process needs
  and nothing else, and the services refuse a host signed with any other identifier.
- `vectors` (`Tools/crypto-vectors/check.sh`): the Swift crypto matches Signal-Desktop's both
  ways. Desktop's TypeScript still produces the committed vectors, and upstream's code decrypts
  what Swift encrypts.

## 2. Before the first run

- **Swift:** Xcode with the macOS 27 SDK. `Tools/build-app.sh` must work, which also applies
  `Tools/vendor-patches` to the submodules.
- **Lean:** `brew install elan-init`. Each slice's `lean-toolchain` pins Lean 4.35.0, which elan
  fetches. The scripts load `~/.elan/env` themselves.
- **Native reference for interop tests.** `Tools/qa.sh interop:prepare` initializes the pinned RingRTC checkout, fetches its verified WebRTC artifact and builds the reference library. The full QA suite includes this step. The production app build and `calling:staged` run independently of it.
- **Vectors:** Node 22 or newer, the `Signal-Desktop` checkout, and network for the first
  `npm install`.
- **Peer requirements:** with `SIGNALSAFE_SIGN_IDENTITY=<identity>` set (for both
  `build-app.sh` and `check-sandbox-profile.sh`), the check also proves that an ad-hoc-signed host
  with the app's own identifier is refused. Without it, that case is not tested.

## 3. Traps

- **A missing oracle skips its conformance suite, silently.** Each conformance suite is
  `.enabled(if: <Slice>Oracle.available)`. The oracle is `Verification/<Slice>/.lake/build/bin/oracle`,
  and `.lake` is not committed. On a fresh clone a plain `swift test` therefore passes while
  skipping every Lean comparison. `Tools/qa.sh` runs the `lean:` steps first, which build the
  oracles, and fails a test step whose log says "build the oracle". By hand: run
  `lake build` in each `Verification/<Slice>` (or its verify script) first, and look for that
  phrase in the output.
- **A stale oracle tests the old model.** After changing a Lean model, run its verify script (it
  rebuilds) before running `swift test` alone. `Tools/qa.sh` rebuilds every oracle before each test
  step.
- **Don't use `swift test --skip Live` in SignalMediaService.** It also skips the broker's
  `aLateNoticeAboutAnOldSessionLeavesTheLiveOne`, the only test of an old session's end.
  The live network tests are already off unless `GIPHY_LIVE` or `LINK_PREVIEW_LIVE` is set.
- **One verify script at a time.** They build the same packages, and SwiftPM serializes builds of
  one package. `Tools/qa.sh` runs everything in sequence.
- **`UPDATE_EXPECTED=1` rewrites `audit-expected.txt` and `explore-expected.txt`.** Use it only
  when you meant to change what a slice states, and read the diff: it is the list of changed
  definitions and statements.
- **The SignalUI tests open a small blank window** for under a second
  (`AnimatedImageTests.aTimelineViewPlaysTheFrames`: SwiftUI only drives a `TimelineView` in a
  window).

## 4. What to run after a change

`Tools/qa.sh --for-release` before a release (§7 says what it needs; without it there is none). For a smaller change, the steps that cover it.
The slice's README says everything its rig covers.

| You changed | Steps |
|---|---|
| `CodecCore`: `ByteSlice.swift` (byte cursor), `Parser.swift`, the bit readers | `lean:codecs` `test:codecs` `lint:codecs` |
| A decoder in SignalCodecs (PNG, GIF, WebP, JPEG, HEIF, AV1, HEVC, H.264, audio) | `test:codecs` `test:media` `lint:codecs`. Include `lean:codecs` for GIF, PNG and WebP animation limits. |
| `MediaXPCInterface` (`XPCTransport`, `MediaXPC`, `Containment`, `WebServices`), a service's handler or `main.swift`, a `.sb` profile | `lean:broker` `test:media` `app:sandbox` |
| SignalCore `AttachmentCipher`, `AttachmentDownloadManager`, `HTTPClient` | `lean:attachments` `test:core`. Run `lean:attachments` also after changing Queue lifecycle or Media permission definitions. |
| SignalCore `MediaAvailability`; the app's image cache and viewers (`SignalSession`, `MediaAvailability.swift`, `MediaViewer.swift`) | `lean:media` `test:core` `test:app` |
| `MessageSender`, `GroupSender`, `SocketManager` | `lean:send` `lean:group` `test:core` |
| Timer versions, profile gates, storage sync, reply erasure, export recovery or aggregate admission | `models` `lean:system` `test:core`. Review the [Swift and Lean boundary](Verification/System/README.md#source-generation) and the [Desktop comparison](Verification/System/README.md#storage-conflicts-and-desktop-parity). Regenerate the checked-in Swift predicates when necessary. |
| `MessageReceiver`, `GroupMessageGate`, `StoryReceiver`, `BlockedList`, `ConversationState` | `lean:receive` `test:core` |
| Incoming message effects in `MessageStore+Attachments`, `AttachmentPolicy`, `NotificationPolicy` or delivery receipts | `lean:receive` `test:core`. The two effects tests compare persisted rows, message events, notification candidates and queued work. |
| `SystemNotifications.swift`, notification preview settings or localized notification text | `lean:receive` `test:app`. The Receive step checks the title and body in every bundled locale. |
| `MessageModifiers`, `MessageStore` | `lean:modifiers` `test:core` |
| A new, renamed or deleted source file in SignalCore, SignalMediaService or SignalRingRTC; a Lean file; a verify script | `models` `lean:runners` |
| View-once media, including `ViewOnce.swift`, `Messenger.openViewOnce`, `TimelineMessage.isViewOnce`, drafts and sender cleanup | `lean:system` `lean:media` `lean:modifiers` `test:core` `test:app`, and one real view-once photo in the app |
| Disappearing messages, including `ConversationState.startTimers`, `deleteExpired` and the generated `expiresAt` column | `lean:media` `test:core` |
| `SendLog` | `lean:resend` `lean:send` `test:core` |
| `JobQueue`, `SignalClient` worker handoff, `Unlinking`, `DeviceLinker` relink policy | `lean:queue` `lean:identity` `test:core`. The Identity audit includes the Queue handoff definitions. |
| `Identity`, `ProtocolStore`, `Messenger+IdentityApproval`, `StorageRecords+Conversations` | `lean:identity` `lean:send` `test:core` |
| libsignal identity-store interface or a change to the Identity, Group or Resend Lean definitions | `lean:identity` `lean:group` `lean:resend` `lean:send` `test:core`. Review the Send audit diff for changes to imported definitions. |
| `Calls.swift`, `CallsExtras.swift` (group rings, peek, raised hands, reactions), `CallLinksAndPresenting.swift`, SignalUI `ScreenShare.swift` | `lean:calls` `test:app` `test:ui` |
| SignalRingRTC (`RingRTC`, `RingRTC+Events`, `Call`, `GroupCall`, `CallXPC`, `CallService`), `CallingService`, `Sandbox/SignalCalling.sb` | `lean:callboundary` `test:ringrtc` `test:core` `lean:calls` `app:sandbox` |
| SwiftCalling speech codec, ICE, SRTP or TURN | `lint:calling` `test:ringrtc` `calling:speech` `calling:speech-relay` `calling:turn-streams` |
| SignalRingRTC `CallLinkRootKey` (call-link keys, era ids) | `test:ringrtc` (compared with ringrtc's own) |
| Voice-note recording (`VoiceNoteService`, `MediaXPCClient.recordVoiceNote`, the app's `VoiceRecorder.swift`), `Sandbox/SignalVoiceNoteEncoder.sb`, `Serein.sb`'s microphone rule | `lean:broker` `test:media` `app:sandbox` (it records a second from the terminal's microphone), and one real voice note in the app |
| SignalUI components | `test:ui` (the snapshot tests compare with upstream Storybook captures) |
| Transport padding (`MessageSender.pad`, `MessageReceiver.unpad`); a key derivation (`StorageService`, `Stickers`, `StorageRecords.roomId`, `ProfileService.accessKeyVerifier`, `ProvisioningCipher`, `DeviceNameCipher`); profile padding (`ProfileService`); `AttachmentCipher.decryptV1` | `lean:crypto` `test:core` `vectors` |
| Other crypto in SignalCore | `vectors` `test:core` |

## 5. When a step fails

- **Lean steps 1–4:**
  - **1:** an escape hatch was added.
  - **2:** a proof no longer checks (`lake build` output in the log).
  - **3:** the audit differs. A definition a theorem depends on, or a statement, changed. Read
    what the theorem now says before accepting it with `UPDATE_EXPECTED=1`.
  - **4:** the explorer found a different verdict.
- **Step 5:** production and the model disagree. The log names the first event where they part
  ("disagree at step N", with both states). Fix production or the model, whichever is wrong.
- **Test steps:** the log has each failing test, with Swift Testing's `✘` lines and XCTest's
  `error:` lines. A "build the oracle" failure means a `lean:` step has not run (§3).

## 6. Baseline

The Lean column counts statements in `audit-expected.txt`. The December 19
development runs updated the model counts and the Swift counts for the core,
app, media service and codec packages. They include one skipped optional SFU
endorsement fixture in core. The full sandbox row and the remaining package
times below are historical. See the JSON report for release evidence.

2026-11-11, on top of 3c15ad7 with the changes committed after it; the whole run took about an
hour. The SignalMediaService, SignalUI, SignalCore and app tests, Broker, the lint, the sandbox
check and the vectors are from a second run after the fixes that run needed; everything else is
from the first. `lean:crypto` and `test:core` are from a later run, when the crypto slice was added.
`lean:callboundary`, `lean:broker`, `lean:calls`, `app:sandbox` and the RingRTC, SignalCore, media
and app tests are from 2026-11-12, after ringrtc moved into SignalCalling.xpc. The SignalCore,
SignalUI and app tests were rerun later that day, after the unconnected controls were wired up.

| Step | Lean theorems | Swift | Time |
|---|---|---|---|
| `lean:attachments` | 27 | 16 tests | |
| `lean:broker` | 19 | 5 tests | |
| `lean:callboundary` | 67 | 21 tests including 128 endpoint and room combinations, 200 endpoint runs, 66 SFU admission schedules, 1,024 roster cases, 32 reconnect schedules and 2,048 media transitions | |
| `lean:calls` | 15 | rig: 16 tests | |
| `lean:codecs` | 19 | 6 tests plus two Darwin arm64 object comparisons | |
| `lean:crypto` | 35 | rig: 10 tests | |
| `lean:group` | 8 | 9 tests | |
| `lean:identity` | 20 | 4 tests | |
| `lean:media` | 38 | 16 tests in 2 runs | |
| `lean:modifiers` | 17 | rig: 3 tests | |
| `lean:queue` | 20 | 9 tests | |
| `lean:receive` | 46 | 29 tests in 2 runs | |
| `lean:resend` | 14 | 7 tests | |
| `lean:send` | 41 | 14 tests | |
| `lean:system` | 401 | 157 tests in 3 runs with the Desktop checkout, plus signed Keychain checks, 3,125 modification histories, 256 UTF-16, 960 schedule and 896 recipient comparisons | |
| `dependency:contracts` | | 19 tests in 2 runs | |
| `test:codecs` | | 246 tests (15 test runs) | 0.8 min |
| `test:core` | | 673 tests including optional comparisons | 2.5 min |
| `test:i18n` | | 24 tests | 5 s |
| `test:media` | | 99 tests | 13 s |
| `test:ringrtc` | | 172 tests including optional fixtures | 1.5 min |
| `test:ui` | | 630 tests | 7.5 min |
| `test:app` | | 84 tests in 2 runs | 12 s |
| `lint:codecs` | | ok | 3 s |
| `app:sandbox` | | build, then `check-sandbox-profile: ok` | 2.5 min |
| `vectors` | | upstream read all 34 Swift outputs | 5 s |

The `lean:` steps have no time: they were timed with the planted bugs that the scripts no longer apply.
Update this table when the counts change on purpose.

## 7. Releases

### Reading the evidence

The System step compares the generated policy source byte for byte, checks all
120 input combinations and runs isolated mutation checks. Release evidence
requires the mutation result, the pinned Desktop comparisons including three-device
replay, the migration tests and seven
[PolicyCore ARM64 object matches](Verification/System/README.md#source-generation).
It also checks 35 parsed application call sites, randomized Desktop histories
and both crash points in a block-and-delete transaction. `app:sandbox` runs
the native transition probe and checks all 133 modeled instructions of the
four typed methods in addition to the seven Boolean policies. The
[group reply model](Verification/System/README.md#group-replies-across-asynchronous-work)
requires the queue suspension tests, membership histories and persistent
SQLCipher replay. The latter checks 147,456 replica projections.
To compare the reviewed sources and tracked
dependencies with a prior release, run `python3 Tools/check-policy.py --compare v0.2.11`
with the desired tag. This comparison describes source changes. It does not
assert equivalence of the resulting binaries.

Run `Tools/release-qa.py report` to print the JSON report for this checkout. For a local
copy after QA, use `Tools/release-qa.py report > .build/qa/verification-report.json`.
The report lists the commit, tree, required steps still missing, recorded log hashes,
audited theorem names and [obligations](Verification/assumptions.json) for each model.
Schema 2 reports model proofs and finite comparisons in `checked_obligations`.
The `assumptions` list identifies remaining dependencies, including the
conditions under which the new composition and machine-code checks apply.
A dirty checkout reports no release records, even after successful development tests.
The `release_ready` field concerns the existing QA gate. A passing gate cannot establish
the assumptions, refinement of Swift to Lean or verification of the complete binary.
The `object_checks` entries for `CodecCore.frameCapacity` and `CodecCore.fitsCount` use the
[Darwin arm64 leaf check](Verification/Codecs/README.md#animation-capacity).
A release record for `lean:codecs` requires both object matches and Swift tests.

The release build writes local `.verification.html`, `.verification.json`,
`.linked.json`, `.arm64.zip`, `.arm64.zip.sha256` and `verify-release.py` files alongside the installer.
The dashboard compares the inventory
with the previous reachable version tag when available. It includes the generated
functions, pinned reference cases, selected linked functions, executable digest,
assumptions, test references and missing steps. Only the DMG and its checksum are uploaded.
The decision inventory joins the reviewed SwiftSyntax bindings, generated
entry names, audited theorem names and linked proofs. A listed test is a
coverage reference. Its run status comes from the separate QA records.
Unmodelled files and exclusions are enumerated from Verification/coverage.txt.
The [independent ARM64 check](Verification/System/README.md#independent-execution-of-the-signed-code)
runs at signed-app and installer staging time. The first run fetches pinned
Lean sources via Git. To warm the cache before offline work, run
`python3 Tools/check-independent-isa.py --prepare`. Use `--self-test` with
`Tools/check-linked-policies.py` to additionally check rejection of an altered
shared predicate by the independent evaluator. The linked JSON retains raw
instructions and per-image proof results. These are separate from the
static proof count and the 15,780-case Swift probe.

[Production dependencies](Verification/obligation-paths.json) lists the
reviewed Swift files for every checked or open obligation. The model gate
rejects missing IDs, duplicate links and paths outside the source inventory.
An external obligation can have no Lean basis. Keep its residual in the
report until the stated implementation or environment condition is covered.

The ARM64 archive contains a Python 3.11+ runner, Lean model sources,
the exact pinned reference modules and licenses, symbols, raw words and
proof evidence. Obtain the archive and its checksum through a trusted channel.
With the archived Lean version installed, use the standalone verifier from
a trusted source. Supply the expected SHA-256 independently. The archive
contains executable Python and Lean code.

```sh
python3 -I verify-release.py --sha256 DIGEST Serein-VERSION.arm64.zip /path/to/Serein.app
```

The verifier checks the digest before extracting into temporary storage.
An extracted executable also works. The runner verifies the binary digest,
extracts its code without a linker map and rebuilds the Lean checks. It does not
need Swift, a repository checkout or network access. It reproduces the digest
of the CPU evaluator results for comparison with the recorded hardware run.

For development, `python3 Tools/check-linked-policies.py /path/to/Serein.app --incremental`
reuses local results for unchanged instruction ranges and their callees.
Changes to source inputs, toolchain or the reference lock invalidate the
cache. Changing the hardware outputs forces timer replay. The frame check
always runs. Incremental mode cannot write evidence or run the release self-test.
Release and archive checks start from fresh reference builds.

When the signed-image comparison reports a policy mismatch, the full checker
also attempts a fresh proof from the same bytes. It writes a review report to
`.build/qa/compiler-review-*/candidate.json` and still fails the original check.
For a manual comparison with a prior successful build, run

```sh
python3 -I Tools/arm64-bundle.py regenerate /path/to/Serein.app \
  --baseline .build/qa/linked-policies.json --output candidate.json
```

Use a new output path. Omit `--baseline` to skip the instruction and address
diff. A candidate can prove compatible changes without updating approved
programs or granting release credit. Review unsupported words, ABI, frame
layout, path shapes and symbol coverage before accepting a new build.

To preview it locally, run the following from the repository root.

```sh
mkdir -p .build/qa
Tools/build-app.sh --policy-check > .build/qa/isolated-build.log
python3 Tools/verification-dashboard.py --output dist/lean-experiment.verification \
  --app "$(tail -1 .build/qa/isolated-build.log)" --linked .build/qa/linked-policies.json --baseline v0.2.11
```

Add `--bundle dist/lean-experiment.arm64.zip` to export a development replay archive.

Use the linked report produced by that build. The dashboard reads the supplied
report and never grants a release record for it. Omit both `--linked` and `--app` for an inventory only.
For a preview with local results, pass `--development-log PATH` for each successful
`Tools/qa.sh` summary from this base commit. Release reports reject this option.

The linked report contains the executable and map digests, source tree and
commit, tool versions, SDK, dependency pins and local patch digests, generated
Swift digests and per-file Lean and audit hashes. The dashboard recomputes
the executable and input identities before accepting the report. Releases
also compare the installer digest with its checksum file. The code record key
includes compiler and dependency identities. These checks detect stale local
artifacts. They assume a trusted build machine and do not promise identical
signatures or bitwise reproducibility across machines.

Use `node Tools/upstream-storage-merge.mjs --write-linked-sync` to regenerate
the linked-device histories after a Desktop pin change. Review 32 schedules
on three replicas with 1,440 total observations. In addition to the recipient
states, check duplicate handling, early edits and the displayed revision.

Use `node Tools/upstream-storage-merge.mjs --write-acks` to refresh the
acknowledgement fixture when reviewing a new Desktop pin. Check the original
and edited recipient states and the visible status after each event. The
System step runs 2,304 transitions across 128 histories.

The System step runs 896 recipient selections from pinned Signal Desktop.
Use `node Tools/upstream-storage-merge.mjs --write-delivery` when reviewing
a new pin. Compare normal and story selection separately, including an edit
whose audience differs from the top-level message, duplicate distribution
lists, membership changes and recipients already marked sent.

The System step checks notification profiles against 960 observations from
five time zones in the pinned Desktop implementation. The profile fixture
includes the previous and current calendar anchors, scheduled eligibility,
notification decision and next scheduled start and end. When reviewing a
new pin, use `node Tools/upstream-storage-merge.mjs --write-profiles` and
inspect the changes before updating the reviewed fingerprints.

The System step compares the shipping Swift body-range renderer with Lean
and a pinned Signal Desktop fixture. Run `sh Tools/check-rich-text.sh` after
building the System oracle to repeat just that comparison. The Desktop job
also runs the pinned range renderer and checks the fixture byte for byte.
When reviewing a Desktop pin change, `node Tools/upstream-storage-merge.mjs --write-ranges`
updates only the range fixture. Review both the node splits and the spoiler
groups before updating the source fingerprints.

The daily upstream job runs the Desktop comparison on a separate read-only
hosted runner. For a locally fetched stable tag, use
`python3 -I Tools/desktop-drift.py --tag v8.39.2`. The daily job compares
every stable release newer than the pin. Use repeated `--tag` options and
`--report path.json` for a local batch. The CI artifact records each release,
changed sources, difference counts and the first changed case in each category.
Harness failures are reported separately from semantic changes. The candidate outputs go
into a temporary directory. Changed decisions, a missing extraction point or
a failed comparison stop the job. Review the report before changing a pin.

The upstream workflow also checks new stable releases of the
`@signalapp/libsignal-client` Node binding against the pinned Desktop vector
fixture. The daily and manual runs compare every newer stable version.
Changes to pins, fixtures or comparison scripts on main and lean-experiment
also run the comparisons. Only scheduled and manual runs can open issues.
Each comparison installs dependencies in a temporary directory on a hosted
runner. It reports changed categories separately from setup and execution
failures. Any difference or failure stops that job. To compare an explicit
version using the local npm cache, run

```sh
python3 -I Tools/libsignal-drift.py --offline --client 0.108.8 --report .build/qa/client.json
```

The baseline requires the Desktop checkout at the vector revision. Omit
`--offline` to allow npm downloads. Run candidates on an isolated runner.
The Node comparison covers the Desktop binding. For a native libsignal
bump, prepare the patched FFI and mock server, then run
`sh Tools/check-libsignal-upgrade.sh` with Signal-Desktop at the commit in
the vector file. [Dependency contracts](.github/workflows/libsignal-contracts.yml)
runs on relevant pushes to main or manual dispatch using the release runner
labels. It needs the macOS SDK, Swift, Rust, Lean, Python and Node 22+.
It checks identity, group, resend, send and crypto contracts and runs the
Desktop comparisons in both directions. It does not update submodule pins or
regenerate the committed expectations.

Changes to either gitlink also trigger a native RingRTC build. After preparing
libsignal, run `Tools/qa.sh interop:prepare dependency:contracts` locally.
The required step checks both pins before and after the Swift vector tests and
RingRTC lifecycle, audio coding and video recovery tests. The release gate
checks both hashes and the named test results. RingRTC remains a test reference.

Pass an isolated signed app as the second argument to
`sh Tools/check-sandbox-profile.sh --peers-only /path/to/Serein.app` to
exercise its parser with temporary hosts. With the default app build,
`Tools/check-sandbox-profile.sh --peers-only` checks
the signed profiles, peer maps and local message parser handshake. The narrow
run skips audio, camera and web services. Release QA uses the full sandbox step.

`Tools/qa.sh lean:callboundary` includes the local
[SFU admission comparison](Verification/CallBoundary/README.md#6-sfu-admission-and-call-link-endorsements).
It needs the pinned dependencies and Lean. The local test issues real test
endorsements with libsignal and runs without a calling backend. The optional
`calling:sfu` run separately checks real upstream admission responses.

Run the upstream admission check from the repository root. The first run
downloads the pinned source and Rust dependencies.
It requires the project's normal Swift prerequisites, rustup and protoc.

```sh
sh Tools/check-sfu-admission.sh
```

By default the script builds Signal Calling Service at
`8718215e64a7259e88d9731a24491664ed0e0532` under `.build/qa` after applying
the fixture-only patch to match the conference era and allow endorsement
delivery. To use an existing patched binary set `SEREIN_TEST_SFU_ENDORSEMENT_BINARY`.
The backend runs on loopback. The fixture checks local admission and signed
issuance using test credentials. Rerun it to replace expired responses.
This additional integration check is separate from the 30 release steps.

To include both optional fixtures in package QA, use the fresh endorsement file
from that run and generate histories from the pinned Desktop checkout.

```sh
(
  set -e
  export SEREIN_DESKTOP_HISTORIES="$PWD/.build/qa/histories.json"
  node Tools/upstream-storage-merge.mjs
  export SEREIN_TEST_SFU_ENDORSEMENTS="$PWD/.build/qa/sfu-admission-verified.json"
  Tools/qa.sh --serial test:core test:app
)
```

Check `.build/qa/test:core.log` for passes from `randomizedDesktopHistories`,
`persistentDesktopHistories` and `verifiesUpstreamSFUAdmissionEndorsements`.

The `models` step checks the assumption IDs, responsible components, statements,
enforcement descriptions and Swift test references. Every model needs at least one entry.
Use `null` for obligations without a supporting test. Review the referenced file and
the model README to establish which behavior was exercised. A change to this JSON
inventory changes the recorded code key. Changes to ordinary Markdown do not.

`Tools/release-binary.sh` writes a local `dist/Serein-<version>.verification.json`
next to the image and checksum. The existing upload still includes only the image
and checksum. The report describes the source checkout and the gate's records.

### Running the release gate

`Tools/release-binary.sh <tag>` builds and uploads nothing until the QA has passed on exactly the
commit that is checked out. There is no option to skip that. For a build to try out, use
`Tools/make-installer.sh`.

```
Tools/qa.sh --for-release     # on a clean checkout of the release commit (VERSION already set)
Tools/release-qa.py gate      # what release-binary.sh asks
```

A release needs every step that `Tools/qa.sh --release` lists: the models check, every Lean slice,
the runners, every package's tests, the lints, the built app's sandbox and calling
checks, and the crypto vectors. `calling:staged` makes a call through the built app's service and needs
coturn (`brew install coturn`, or `SEREIN_TURNSERVER`). The other `calling:` steps are not among them:
they need an SFU built by hand, or take long. Run those for a change to calling.

**What counts.** `Tools/qa.sh` records each step that passes in `.build/qa/records/`, for the
code of the commit. It doesn't count a step when:
- something was uncommitted before or after it, an untracked source file included, or a
  libsignal, RingRTC or GRDB checkout differs from the pinned commit;
- it did less than it should: `SKIP_…`, `UPDATE_EXPECTED`, a
  `SEREIN_…_CASES`, `SEREIN_…_TRACES` or an oracle of your own was set, its log says something was skipped, or no test ran.

A failure takes an earlier pass back. A step that has passed on the commit is not run again, so after
a failure only what is left runs. After any change to the sources, the models or the scripts
everything runs again; the gate then names the models that are stale.

**What doesn't count as a change.** Documentation (`.md`, `.github/`, `macports/`) and whole-line `//`
comments in Swift. Only `models` and the lints, which read them, run again: about three minutes. A
comment after code on the same line counts as code, and so does every comment in a file where a
`//` line could be something else (one with `/*` in it, for example).

The records are on the machine that ran the QA. They guard against forgetting, not against someone
who writes them by hand. `.github/workflows/release-binary.yml` runs the QA before it builds. It has
not been run since that was added, and its runner needs everything §2 lists; without it the
workflow fails and attaches nothing.

**What the gate does not see.** Local changes inside `vendor/` (the build applies its own patches
there) are not compared, only the commits. Tests that need a server or a device are skipped inside
the package steps: the TURN, SFU, DRED and ALSA ones.

## 8. A new Signal Desktop version

This is where the tests earn their keep. Port the changes, run everything with the tests as they were
(`Tools/qa.sh`), and go through each failure:
- **Signal changed the behaviour on purpose:** follow it, and change the test or its data. 8.39's new
  font needed new `gvar` fixtures, for example.
- **The port broke something, or shows a fault of ours:** fix the code and leave the test. 8.39 draws
  only 5000 emoji of a text as pictures, which showed that our text layout was quadratic.

Find out which of the two it is before changing a test. `vectors` compares the encryption: a difference
there beyond `desktopCommit` and upstream's error texts is a change to look into, not to accept.
