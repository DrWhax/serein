# The calling boundary: what the calling service can make the app do

The thirteenth verification slice. Serein’s Swift calling engine runs in its own sandboxed process,
SignalCalling.xpc. That process reads what remote peers send (RTP, RTCP, ICE, call
signalling), so it is the part of Serein most exposed to an attacker, and this slice treats it
as compromised. It covers two things:
- **what the service's events may make the app do**: send signalling, show an incoming call,
  send call messages and group messages, report a group ring;
- **the app's endpoint in the service and its generations**: what happens when the service
  crashes or is ended, and what a call made before that may still send.

The slice has three parts:
- a Lean 4 model of `RemoteCallEndpoint` (`Packages/SignalRingRTC/Sources/CallXPC`) and of
  RingRTC's handling of the service's events (`RingRTC.swift`, `RingRTC+Events.swift`, `Call`,
  `GroupCall`), with machine-checked proofs;
- a Swift rig that runs the production Swift `RingRTC` API, over production `RemoteCallEndpoint`, against a
  hostile calling service.
- A [call-link admission model](#6-sfu-admission-and-call-link-endorsements) and a Swift comparison
  using RingRTC, SignalCore and locally issued libsignal endorsements.

**The app is not formally verified.** The proofs are about the model.

```
Tools/verify-callboundary.sh                 # everything
SKIP_SWIFT=1 Tools/verify-callboundary.sh    # the Lean side only
```

## 1. The boundary

**The adversary is the calling service.** It can:
- send any event, at any time, while the client's endpoint is live (events reach the app only
  through the live endpoint's event wait);
- choose the call ids and group call client ids it answers;
- claim any participants for a call;
- lose the client's endpoint at any time, as a crash or the app ending its session does.
  RingRTC also ends an idle endpoint itself (`retire`, once no call, group call client,
  request or warm-up is left): in the model that is `crash` followed by the `wait` that finds it,
  both of which may happen at any time, so the properties below cover it.

**What it may make the app do.** Each request is judged in the state it arrives in:

| Request | Allowed only |
|---|---|
| 1:1 signalling (offer, answer, ICE, hangup, busy) | to the peer of the current call under that call's id, or to the sender of an offer the app passed in under that offer's id |
| An incoming call | for an offer the app passed in, from that offer's sender |
| An unscoped call message | to ourselves or a member of a Signal group supplied by the app via `setGroupMembers` |
| A room-bound call-link message | after the admission and independent roster checks in §6 and §7 |
| A group message (rings and their cancellations) | to a Signal group with a call client, or one whose ring the app just cancelled, and only if every recipient passes as a call message |
| A group ring | from someone whose call message the app passed in, recently |
| `onEnded` of a group call | for a client the app has |

Upstream runs ringrtc inside the app, so it makes none of these checks; here they are stricter
than upstream. SFU requests (ringrtc's HTTP) go through the app only to the configured SFU
(`CallingService.isSFU`, unit-tested in SignalCore's `CallingSFUTests`, not modelled here).

**Generations.** The client's endpoint has a generation:
- A command runs on the live endpoint, or on a new one when there is none. `setSelfUuid` is
  replayed onto a new endpoint first; it is recorded before it runs, so even a run that fails
  gets it replayed.
- A command from a call or a group call carries the generation it was made on, and is refused
  once that generation has passed. Such a command may come from any group call object the app
  made, even one RingRTC no longer has: CallingService and the call UI keep theirs after a call
  ends, and a "leave" pressed after a crash comes from exactly such an object.
- A command or event wait that finds the endpoint gone moves the generation on.
- The next wait reports the loss once. RingRTC then ends the current call and every group call
  client made on a lost generation.

## 2. What is proved

| Theorem | Statement |
|---|---|
| `step_out` | **Everything the app does for the service was allowed** (the table above) in the state the request arrived in. |
| `stale_refused` | **A command made on a passed generation reaches nothing.** |
| `inv_reach` (`cmdsGen`) | **A command reaches only the endpoint of the generation it was made on**: nothing a call or group call from before a loss sends reaches the endpoint that replaced the lost one. That endpoint numbers its own calls and clients afresh, so this matters. |
| `inv_reach` (`callGen`, `groupGen`), `gens_report` | **A reported loss ends everything made before it**: once a loss is reported, the current call (unless it has ended) and every group call client were made on a generation not yet lost. |
| `inv_reach` (`configured`) | Once `setSelfUuid` is known, the live endpoint has it. |
| `send_cases`, `send_none_cases` | The four things a command can do: be refused, find the endpoint gone, run on the live endpoint, or run on a new one (with `setSelfUuid` replayed). Without a generation it is never refused. |
| `reported_only_refused` | A helper-reported call-link participant cannot by itself authorize an unscoped message. |

`message-to-app-known` previously failed when the helper reported one participant
and requested an unscoped send. The former counterexample is now a regression
example in `Proofs.lean`. The explorer requires the property to hold.

## 3. What is only tested against Swift

**`CallBoundaryConformanceTests.randomRuns`** (SignalRingRTC) runs 200 runs of 25 events
against production RingRTC over production `RemoteCallEndpoint`. The hostile calling service is
an in-process XPC listener that speaks the service's requests.
- **App calls:** `setSelfUuid`, `startOutgoingCall`, offers and opaque call messages handed in,
  Signal group calls and call-link calls, `setGroupMembers`, call and group call commands (from
  any group call object the app made, ended or not), and ring cancellations.
- **Service events:** incoming calls, signalling, call messages, group messages, rings, ended
  calls, remote devices and ended group calls. They involve three peers, four users (one of
  them ourselves), two groups and three clients.
- **Crashes:** the service loses the client's endpoint, and the event pump finds and reports
  the loss.

After every event, production must reach the model's state:
- the endpoint, its generation and the losses reported;
- the current call;
- the group call clients and their generations;
- every request the app carried out for the service;
- every command the service ran, with the endpoint it ran on and whether it came from RingRTC,
  the call or a group call.

Every kind of request must be carried out at least once over the runs.

Not exercised by the rig, only by the proofs and the explorer:
- the window passing (120 s in production);
- a loss found by a command rather than by the event wait (the rig waits for the pump).

**Also tested elsewhere:**
- `RemoteEndpointTests` (a real loss over XPC ends the call, the next command starts afresh);
- `EndpointChecksTests` (each check, both ways);
- `LoopbackCallTests` (real 1:1 calls and video frames through the service's handler over XPC);
- `Tools/check-sandbox-profile.sh` (a real call between two endpoints in the sandboxed service;
  the service gone once its host's session ends).

## 4. Production changes made for this slice

- **`mayMessage`:** call messages go to ourselves, to members for Signal group calls, and to
  participants only for call links. It used to accept the service-reported participants of any
  group call, which let a compromised service name anyone.
- **`setSelfUuid`:** RingRTC keeps our uuid (`selfUuid`), so ring answers and keys for our other
  devices pass. `RemoteCallEndpoint` records `setSelfUuid` for replay before running it.
- **Losses:** a loss ends the group call clients in client order (it was dictionary order).

Breaking production on purpose once showed a gap in the model and rig. Only group
calls RingRTC still had could send commands, and a loss removes those. So no stale group call
ever sent one, and dropping the group calls' generation went unnoticed. The model now
keeps every group call object the app made (`held`), and so does the rig.

## 5. Assumptions and limitations

- **Transport.** The XPC transport underneath is the Broker slice's, which models its
  asynchronous requests. The calling service uses its blocking requests (`XPCChannel.sendSync`),
  modelled here only as their outcome: a command runs, or the endpoint is found gone.
  - A blocking request that times out ends the session.
  - The service exits when its session ends (checked by `Tools/check-sandbox-profile.sh`), so a
    timeout is a loss of the endpoint.
- **What the app does with what passes** is beyond the boundary. Examples: CallingService's own
  checks of a ring's group, and the call UI.
- **The service's other events** include audio levels, network routes and peek results.
  The admission model below covers local join state and reported remote membership.
  - The service can lie in them, or end calls at will.
  - It also chooses the ids it answers.
- **The 120 s windows** for cancelled rings and call-message senders are modelled as the window
  passing, at any time.

## 6. SFU admission and call-link endorsements

The selective forwarding unit (SFU) supplies a conference roster and can issue
endorsements for call-link signaling. [Admission.lean](CallBoundary/Admission.lean)
separates three decisions.

1. **Admission.** The lobby specification describes one approval-required
   conference with one device per guest. Only confirmation of approval moves
   a pending guest to joined. Denial, removal and blocking are terminal for
   that attempt. An admin command alone changes no client authority. The
   roster callback supplies the confirmed change separately.
2. **Audience.** A new send requires the right room, a joined local caller
   and a nonempty, distinct audience of up to 4,096 current remote members.
   The model tracks one retained membership check. Removal retires it, even
   if that participant rejoins. Leaving clears the roster, handle and cache.
3. **Delivery route.** The grouped route requires verified proofs for every
   target at one unexpired epoch. Incremental updates extend an epoch. A
   newer one replaces it. An older response with a valid header and member
   list is ignored. A failed current verification disables lookup. An update
   verified for the same epoch can restore access to previously checked
   entries. If grouping is unavailable, an eligible audience can use individual
   signaling. Unauthorized targets cannot use either route.

`grouped_origin` follows each selected member back through an arbitrary event
history to a verified issuance for the selected epoch. `withdrawal` proves
that a confirmed roster excluding a requested user prevents both routes,
even with a matching cached proof. `removal` and `no_revival` cover delayed
callbacks and distinguish a new authorization from a stale one.

[AdmissionCases.lean](CallBoundary/AdmissionCases.lean) generates 64 schedules
varying update order, missing or rejected proofs, membership changes and
expiry, plus two lobby schedules. Inspect them after building with
`.lake/build/bin/oracle admission` from this directory. Each observation
records the expiry day, usable individual proofs, nine route decisions
(`G` grouped, `I` individual, `-` refused) and the captured scope's validity.

`SFUAdmissionConformanceTests` drives the production RingRTC event handlers
and SignalCore cache with a local endpoint. It verifies every selected batch
using libsignal and the exact requested ACIs. The test stops at the routing
callback. It does not send network traffic, run a media session or model
later network failures. The separate `GroupAdmissionTests` and
`verifiesUpstreamSFUAdmissionEndorsements` exercise an optional upstream
server fixture as described in [QA.md](../../QA.md).

**Trust boundary.** Lean treats the verification result and decoded identities
as inputs. The lobby is an expected server policy. An individual fallback
does not require an SFU endorsement. Both routes require the following check.

## 7. Independent roster confirmation

[CallLinkRoster.swift](../../Packages/SignalCore/Sources/SignalCore/Calling/CallLinkRoster.swift)
constructs its own HTTPS request under the configured SFU base URL. It uses
the app's call-link presentation, derived room ID and link epoch. Redirects
are refused. The response is limited to 1 MiB and 4,096 devices including
pending devices. The app decrypts the joined participants' opaque IDs with
the room's own secret parameters. It ignores pending users as authority.

The local account must occupy its claimed demux ID. The conference ID must
match the reported era and the first confirmed era for this observer. Each
requested account must have a reported device. Every reported device for
that account must match the SFU's joined map. A different demux ID, a stale
response after a roster change or a failed read blocks submission.

Identical requests within two seconds reuse one read. A new read retires
the previous grant. The 15-second maximum age starts at request initiation
on a continuous clock. The send closure checks both the roster grant and
the original local membership immediately before transport submission.
Returning to pending, changing devices or leaving revokes the affected
membership. Failure can delay signaling until another attempt.

**Profile keys.** Existing explicit profile sharing in the local direct
conversation and an unblocked recipient are additional requirements.
The app rechecks both after the roster read and at submission. A scoped
profile-key send stays out of the resend log. This is intentionally stricter
than [Signal Desktop 8.39.1's one-time call share](https://github.com/signalapp/Signal-Desktop/blob/6f9c4d712cef2cce9058d0427c1cf782a5e2953e/ts/services/calling.preload.ts#L1999-L2053)
and [its profile-key job](https://github.com/signalapp/Signal-Desktop/blob/6f9c4d712cef2cce9058d0427c1cf782a5e2953e/ts/jobs/helpers/sendProfileKey.preload.ts#L88-L103).

[Roster.lean](CallBoundary/Roster.lean) proves agreement for every target,
exclusion of pending-only entries, expiry and the local profile permission
requirement. Its `roster` oracle produces 1,024 cases checked against Swift.
Other tests suspend a roster response across a removal and rejoin or a
local privacy change. A loopback TLS fixture tests the production request,
room binding, decryption, pending users, authentication failure and redirect refusal.

The comparison protects against a helper naming a recipient absent from
the app's SFU read. Both views still depend on the same SFU. A dishonest
server, a stale server response, or a departure unseen during the grant's
lifetime is outside this guarantee. The participant UI is a reported view.
The check applies to outgoing signaling and profile disclosure.
