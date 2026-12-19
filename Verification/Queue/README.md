# The job queue, shutdown and account lifecycle

The fifth verification slice: SignalCore's `JobQueue` actor. It contains:

- a Lean 4 model of the actor (`start`, `stop`, `stopAndWait`, `poke`, its run loop and `execute`)
  with an explicit scheduler, as in the call model: the loop's next segment, a wake-up, a
  `stopAndWait`'s continuation are pending work that a scheduler event runs, in any order; the
  handler runs outside the actor and returns when the environment says, however it says;
- machine-checked proofs of shutdown's postcondition and of the other properties below, and an
  existence theorem constructing one terminating drain schedule;
- a Swift test that runs the real `JobQueue` on a real database with handlers held at gates.

**The app is not formally verified.** The proofs are about the model.

```
Tools/verify-queue.sh                 # everything
SKIP_SWIFT=1 Tools/verify-queue.sh    # the Lean side only
```

## 1. What is proved

| Theorem | Statement | For |
|---|---|---|
| `Inv.reach` | The invariant: `draining` counts exactly the `stopAndWait` calls not yet returned; one still waiting for the loop implies a loop exists; one whose continuation is pending implies none does; while draining, nothing wants to run and a live loop is cancelled; a cancelled waiting loop has a wake-up pending. | reachable states, any schedule |
| `shutdownClean_holds` | **Shutdown's postcondition**: when a `stopAndWait` returns, no loop exists — no handler running, no selection or finishing pending. | reachable states |
| `noRestartWhileDraining_holds` | `start()` changes nothing while a `stopAndWait` is pending. | every state |
| `oneAtATime_holds` | A step finishes at most one job, and only the one whose handler returned. | every state |
| `drain_can_terminate` | **Existence of a terminating drain**: from any reachable state, there exists a finite schedule of scheduler events and handler returns (no user action, no new job) that returns every pending `stopAndWait`. | reachable states |

This is an existential reachability theorem, not eventual termination on every fair schedule.
The model permits arbitrary stuttering events, so a scheduler can leave a continuation pending
forever. No fairness predicate or universal liveness theorem is currently proved. The safety
proofs hold for every schedule; the Swift rig tests only its documented settled schedule.

Ownership within one queue holds by construction: the loop is one task, and `start()` creates
one only when none exists.

## 2. Production changes made for this slice

**Q1: a session's workers are drained before another session's start**
(`SignalClient.start`). It created a new `JobQueue` (and maintenance, downloads, pre-key task)
without stopping the running session's: two queues over one database would both select and run
the same job. The app does not start a second session in a running process today (it links only
when no account is stored); the guard makes that a property of `SignalClient` instead of the app.

**Q2: quitting starts shutdown and bounds the UI wait.** `applicationShouldTerminate`
uses `.terminateLater` while the client cancels its workers. The process may exit
at the quit deadline even if a handler is still running. A send cancelled this
way can remain queued until the next start. Relinking and deleting data still
await the drain. During unlink, the UI receives a retirement signal tied to the
old Messenger before the worker waits begin. Maintenance, downloads and both
job queues drain concurrently. `UnlinkTests` holds a real job across server
refusal and checks the sibling workers and the final handoff.

## 3. What the rig showed about production

A **failure while stopping counts as the cancellation**: `execute` checks `Task.isCancelled` before
anything else, so a handler that fails — even permanently — after `stop()` cancelled the loop
leaves its job in place, uses no attempt, and runs no failure handler; the job runs again at the
next start. The first model deleted it; the rig disagreed; the model now does what production
does. This is the conservative choice (an error surfacing during a cancellation may be caused by
it), noted here because a permanent failure's handler (e.g. marking a message failed) waits for
the next run.

## 4. What is only tested against Swift

`QueueConformanceTests` (SignalCore): the real `JobQueue` with a zero retry delay, its handlers held
at a gate until the trace says how they end (return, permanent failure, retry, cancellation). After
each user or environment event (`start`, `stop`, `stopAndWait`, `enqueue`, a handler's return) the rig
waits until the actor is quiet (no loop, the loop waiting, or a handler held; every `stopAndWait`
returned or still waiting for a live loop) and compares: the loop's state, `wantsRunning`,
`draining`, the persisted jobs, the jobs finished, and how many `stopAndWait` calls returned; and that
no two handlers ever ran at once. The conformance is for this settled schedule; the safety proofs cover any schedule.
Traces: `traces/regressions.txt` (11) and 300 random traces of 16 events.

## 5. Assumptions and limitations

- Retry delays (`notBefore`) are not modelled; the rig uses a zero delay. Attempts are not counted
  (the rig allows a million).
- The deadline wake-up task (a `Task` that sleeps until a retry's `notBefore`) only wakes the loop; it
  is not awaited by `stopAndWait` and changes nothing else.
- One owner at a time for a queue's partition of the database is a caller obligation.
  Section 6 tests sequential handoffs. The quit drain (Q2) inside AppKit is outside the rig.
- The handler's own unstructured tasks, if it started any, are outside the queue's reach.

## 6. Account lifecycle

[Lifecycle.lean](Queue/Lifecycle.lean) connects the existing scheduler to a projection of
`SignalClient.stopWorkers`, `Unlinking.removeAllConfiguration` and the same-account check
and transaction in `DeviceLinker`. It covers a previously linked device, one queue and its
partition of the jobs table. A normal shutdown retains credentials and pending jobs.
Successful unlink clears both, keeping the previous ACI, chat history and block lists.
Relinking checks the ACI and clears queued work again before installing the new credentials.
The generation number labels a successful link in the model. Swift does not store it.

| Theorem | Guarantee |
|---|---|
| `finish_quiet` | After a completed drain, there is no worker, suspended handler or outstanding stop continuation. |
| `finish_possible` | Every reachable queue has a schedule completing its drain. This requires the handler to return. |
| `shutdown_keeps_pending` | The next session inherits exactly the rows left after draining, including cancelled work. |
| `unlink_cuts_over` | A successful unlink handoff has stopped the previous worker, cannot resume and retains no queued jobs. The owner, history and block lists survive. |
| `different_account_refused`, `same_account_relinks` | Another ACI cannot take over the store. A matching ACI gets a new link with an empty queue. |
| `relink_independent` | Two successful relinks starting with arbitrary prior stores produce identical queue states under the same subsequent schedule. |
| `fresh_work_after_relink` | Every job number waiting, running, finishing or done after any prefix of a new queue's trace occurs in an enqueue within that prefix. |

The last property follows by induction over every queue event. Job numbers are labels,
so the proof allows enqueuing the same number again. It does not claim that labels are
globally unique or that a producer outside the queue has permission to enqueue.

### Swift comparison

`AccountLifecycleConformanceTests.workerHandoff` compares a real GRDB-backed queue with
[LifecycleCases.lean](Queue/LifecycleCases.lean) through `oracle lifecycle`. Job 7 is held
while job 8 waits. Once the drain starts, the handler succeeds, fails permanently, requests
a retry or reports cancellation. Each result runs through three paths.

- Shutdown reopens the existing account and pending jobs.
- Unlink removes the account configuration, then the same ACI links with new credentials.
- A second relink fixture inserts a leftover job between unlink and relink to exercise
  `prepareRelink` independently of the earlier cleanup.

The test compares job rows after draining, owner and credential state, a retained message
and block, and which job the replacement queue selects before and after a new enqueue.
`Tools/verify-queue.sh` also runs `SignalClientTests` and `UnlinkTests` with the mock server,
including rejection of a different account. The 12 deterministic cases are separate
from the queue explorer and the randomized Swift traces.

### Scope

The client must serialize replacement, stop accepting new work for the retiring worker
and wait for the drain. The model admits scheduler events and handler returns during
that interval. It assumes successful database transactions. A failed cleanup, concurrently
started clients, other worker types, retained callers and network requests already handed
to the transport are outside these theorems. History and blocks are abstract values.
The proof covers their preservation, not every configuration table or setting.
