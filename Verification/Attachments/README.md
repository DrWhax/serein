# Attachment authentication and processing

## Aggregate download reservations

[Budget.lean](Attachments/Budget.lean) covers a priority-ordered window of
physical runs across messages. The scheduler admits the longest prefix that
fits its remaining six slots, 256 MiB transfer and media-copy allowance,
192 MiB local ciphertext allowance and eight units of processing work.
A document costs one unit, an image two and a video three. The byte estimate
uses the padded ciphertext length, the response margin and overrun byte and
one extra plaintext copy for media. Charges saturate at the allowance so a
single file approved by the existing per-file policy can proceed alone.

These are scheduling weights. They do not measure heap use, CPU time, the
entire pending queue or long-term disk use. The response and per-file limits
continue to apply. The model proves bounded admission for every list, refusal
when any dimension is over capacity and progress for one job on an empty
scheduler. Swift compares 5,000 prefixes and holds two mock CDN transfers
across a third deferred job. Physical tasks release their charges on return,
including cancellation. No durable download is dropped by the budget.

The ninth verification slice: what an attachment's bytes must pass before anything decodes,
displays or exports them. It contains a Lean 4 model of decryption (`AttachmentCipher.decrypt`)
and of the download pipeline (`AttachmentDownloadManager`, `AttachmentStore`, the response bound
of `HTTPClient`), machine-checked proofs, and Swift tests comparing production with the model.

**The app is not formally verified.** The proofs are about the model. **The cryptographic
primitives are assumed to meet their contracts**: HMAC-SHA256 is unforgeable without the key,
SHA-256 is collision resistant, and AES-256-CBC and the incremental MAC do what libsignal says.

```
Tools/verify-attachments.sh                 # everything
SKIP_SWIFT=1 Tools/verify-attachments.sh    # the Lean side only
```

## 1. The pipeline

1. A pointer whose size exceeds the incoming limit is too big: nothing is fetched.
2. The response is read **no further than** the ciphertext size for the pointer's size plus
   64 KiB. A larger declared length is refused before the body is read, and the transfer stops at
   the limit whatever is declared. An oversized response leaves the attachment pending, to be
   retried.
3. Decryption, in this order:
   - the keys' length;
   - the blob's shape (IV, at least one block, the tag, whole blocks);
   - **the HMAC tag**;
   - the incremental MAC, if the pointer has one (an impossible chunk size is an error);
   - AES-256-CBC with its PKCS#7 padding;
   - the trim to the pointer's size;
   - **the integrity source**: a non-empty digest of the blob, else the plaintext's hash. A
     pointer with neither is refused.
4. The plaintext is re-encrypted under a fresh local key and written. **Only then** is the path
   published. Any failure publishes nothing: the attachment is marked as failed, or too big.
5. Consumers (decoding, export, the thumbnail) read a published path through `decryptLocal`.
   Its MAC fails on a file changed on disk.

## 2. What is proved

| Theorem | Statement |
|---|---|
| `decrypt_ok` | A plaintext comes out only if the keys and shape are right, the tag verifies, the incremental MAC (if any) is valid, the padding is valid, and the integrity source matches. It is no longer than the pointer's size, nor than what decryption yielded. |
| `describe_ok` | **By the contracts, a response passes only if it is the named upload's own blob**, and the pointer had a digest or a plaintext hash. |
| `delivered_holds` | **Unauthenticated bytes never reach decoding or export.** In every reachable state, everything a consumer was handed is the plaintext of the upload its pointer names: not another upload's blob, not forged bytes, not a file changed on disk. It is never longer than the pointer's size. |
| `published_holds` | **Nothing partially validated is published.** An attachment has a path exactly when it is published, and its file holds the named upload's verified plaintext. |
| `Publication.publish_current` | A delayed validated result publishes only for its current job generation and unchanged download/authentication inputs, while live, pending and uncancelled. |
| `fetched_holds` | **Malformed lengths cannot bypass the limits.** A download holds at most the bound for its pointer's size (plus one byte), and only for an attachment within the incoming limit. |

The explorer finds `delivered-authentic` and `published-validated` false when the pipeline
skips decryption's verdict.

## 3. Production changes made for this slice

- **A1: the response bound is enforced during the transfer** (`HTTPClient.bounded`). Before,
  `maxResponseBytes` was checked only after `URLSession` had buffered the whole body in memory,
  so a CDN (or server) sending gigabytes for a small attachment would be read in full first. Now a
  larger `Content-Length` is refused before the body is read, and reading stops at the limit.
  Every `HTTPClient` request benefits: attachments, stickers, contact sync, avatars, storage.
  Streamed responses ask the task's delegate for the server-trust challenge, so it now applies
  the same pinning there (`pinningRefusesOtherRoots` tests it).
- **A2: an incremental-MAC chunk size beyond 32 bits is an error, not a trap.** `UInt32(chunkSize)`
  would have crashed the process on a value from a malformed record.

- **A3: publication checks the state in the writer, after awaits.** Jobs carry durable leases;
  requeueing replaces the lease. Publication compares the original download/authentication inputs,
  pending state, message erasure/expiry and lease. Filenames, captions and flags belong to each
  reference: shared pointers are completed together without overwriting that metadata. Different
  authenticated sources sharing a signature are queued in turn until all pending references finish. Old jobs cannot delete or retry replacements.
  The held-completion regression also verifies GRDB's cancellation of an awaited writer: an
  extra application cancellation flag proved redundant under mutation testing and was removed.
  A stale result may leave an orphan file, but cannot publish it. The migration adds
  `attachment_downloads.leaseId`.
- **A4: running tasks have unique run IDs.** Requeueing the same durable job can overlap its old
  execution. Both tasks remain tracked for concurrency limits, cancellation and `stopAndWait`;
  an old completion removes only its own handle. Section 7 covers the drain after cancellation
  and tests two real downloads held before publication.

## 4. What is only tested against Swift

`AttachmentConformanceTests` (SignalCore):
- **`randomDecrypts`** (3,000 cases):
  - production's `encrypt`, then the blob is changed: a byte changed, truncated, extended, or the
    body changed and re-tagged by a key holder;
  - other keys or a short key; sizes equal, smaller, larger, or far larger than the plaintext;
  - every integrity source, right or wrong;
  - incremental MACs valid, changed, absent, or with an impossible chunk size.

  The descriptors are computed independently: tags and digests with CryptoKit, AES and PKCS#7
  with CommonCrypto and a strict padding check. Production's result (length or error) is compared
  with the model's, and the plaintext with the original's prefix.
- **`randomDownloads`** (300 cases, the real `AttachmentDownloadManager.run` over the mock
  server's CDN):
  - responses that are the genuine blob, another upload's blob, forged bytes, an oversized blob
    or a truncated one;
  - pointers with a right or wrong digest, a plaintext hash or neither, sizes against a random
    incoming limit.

  Checked: what is published and its plaintext, and that a published file changed on disk is
  refused on reading.
- **`boundedTransfer`**: reading stops at the limit. **`pinningRefusesOtherRoots`**: a client
  pinned to Signal's root refuses the mock server, and the correctly pinned one reaches it.

`AttachmentPublicationTests` gates the real download after validation, cancels it before the
writer, then verifies that an uncancelled retry succeeds. Writer-boundary cases also cover pointer
replacement with the same digest, cancellation, erasure, expiry, deletion and requeueing. The
separate `Publication` model abstracts equality of authentication and decoding inputs as a version and assumes the held
bytes already passed the authentication model; composition with Swift is tested, not proved.

`BoundaryReviewRegressionTests` covers overlapping requeues and shutdown, duplicate references
with distinct metadata, and references sharing a signature but requiring different plaintext
trimming. Completion cannot change a replacement's lease.

## 5. Assumptions and limitations

- The contracts above are hypotheses of the model (`describe`), not proved. The rig's
  descriptors are what the bytes actually do, computed with other implementations.
- A plaintext hash covers only the plaintext trimmed to the pointer's size. Bytes past it are
  covered by the MAC, which only the key's holder (the sender) can produce, as upstream.
- The pointer's size is the sender's claim: a larger one yields the padding (upstream does the
  same), a smaller one a prefix. Both are bounded by the limit.
- Thumbnails, screenshots and image information come from the media decoder (a sandboxed
  process) and are validated there (the media and containment work). Here they are only fed the
  verified plaintext.
- Other remote bytes have their own paths: stickers (`decryptV1`: MAC under the pack key),
  contact sync (digest required), avatars (their own ciphers). They share the response bound, not
  this model.
- A cancelled or failed download can leave an unpublished local file behind
  (`deleteOrphans` removes it later); nothing refers to it.

## 6. Files

`Attachments/Publication.lean`, `Attachments/Nonvacuity.lean`, `Attachments/Model.lean`, `Attachments/Props.lean`, `Attachments/Proofs.lean`,
`Attachments/Trace.lean`, `Main.lean` (the `oracle` modes include `decrypt`, `download`, `handoff` and `explore`),
`Audit.lean`, `audit-expected.txt`, `explore-expected.txt`.

## 7. Downloads across unlink and relink

[Handoff.lean](Attachments/Handoff.lean) connects the existing publication decision to
the Queue account lifecycle and Media permission models. A slot represents a single
message, attachment type, signature and reference. Unlink removes the download job
while preserving the stored message and its file reference. Relinking clears jobs again.
The same message can later acquire a new job for the same source.

| Theorem | Guarantee |
|---|---|
| `accepts_iff`, `accepted_visible` | A validated result can publish exactly when the lease and source match, the message is live, and the reference is pending with no file. The resulting path passes the permission check and appears in fetched availability. |
| `revoked_hidden` | A missing, erased or expired message cannot authorize the result or display a retained path. |
| `changed_source_requeued` | A live pending pointer with a changed source under the same signature gets a fresh lease when the current job finishes. |
| `stale_unchanged`, `Fresh.run`, `old_inert_after_*` | After requeue, unlink or relink, every ticket issued before that boundary leaves the entire slot unchanged, after any later sequence of modeled events. |
| `completed_inert` | A completion which consumed its own lease cannot publish twice, even if the source is restored later. |
| `unlink_preserves_media`, `relink_preserves_media`, `other_account_refused` | Successful cleanup preserves the media projection. A different ACI cannot take over the store. |

[Drain.lean](Attachments/Drain.lean) starts when the manager has requested cancellation
and invalidated startup and selection. `tracked_iff` and `quiet_iff` characterize exactly
which task IDs and pending writes must return. `can_drain` exhibits a terminating schedule.
`cutover_safe` combines this barrier with removal of the lease, preservation of existing
media and rejection of earlier tickets. The database image at the barrier includes results
that committed before cancellation took effect.

### Swift comparison

`AttachmentHandoffConformanceTests` compares 38 database scenarios with
[HandoffCases.lean](Attachments/HandoffCases.lean). Each case observes the delayed writer,
completion of any remaining job and a repeat of the original completion. It checks the
pending flag, recorded path and current lease, plus both `MediaAvailability.permits` and
`fetch`. Swift separately compares the exact UUID before and after a stale completion.
The cases use stand-in file paths and call the real writer functions on temporary databases.
They include a leftover job between unlink and relink, both completion orders, source
replacement, cancellation, erasure, expiry and previously published files.

The mock CDN regression suspends two physical runs for one job. Each takes a turn
finishing before the drain while the other stays held. If the replacement committed first,
the retained file still reads back correctly after unlink. If the old run finished first,
the cancelled replacement leaves no published path. A separate test checks startup writes.

Run `Tools/verify-attachments.sh` after changing the writer or the imported Queue and Media
definitions. For individual observations after building, run this from `Verification/Attachments`.

```sh
printf 'oldFirst live\nnewFirst live\nkept expire\n' | .lake/build/bin/oracle handoff
```

### Assumptions

- Lease numbers represent fresh UUIDs in issue order. Production uses equality only.
  Each physical run has a distinct ID. The proof assumes the manager tracks all runs
  and no new work starts during its drain.
- A ticket represents an already validated result. A cancelled operation that never
  commits takes no writer step. Database cleanup and relinking are successful transactions.
- The model checks one current reference. Multiple references, edit history, task
  scheduling, filesystem deletion, and eventual return of external work remain outside
  the proof. The 38 cases supplement the existing randomized byte and download tests.
