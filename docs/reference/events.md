# Durable Events and Local Watches

The schema-v17 SQLite `event_ledger` is Hostwright's durable local event authority. Phase 08 Gate 12 adds a schema-v1 read projection and cursor contract without changing the database schema, event rows, provider APIs, or Control API. Existing `hostwright events` snapshot reads remain timestamp-sorted and read-only; their default page is 100 records and the maximum explicit `--limit` is 1,000.

## Cursor pages

Use `--cursor beginning` to read retained events in durable SQLite append order:

```bash
hostwright events --cursor beginning --limit 100 --output json
```

The response includes `schemaVersion`, `cursorSchemaVersion`, `mode`, `status`, `moreAvailable`, `nextCursor`, and bounded event records. Each streamed event has a database append `position`, an opaque cursor, a SHA-256 `eventReference` over the complete stored redacted record, one fixed event class, up to four validated operation references found in the redacted payload, and an audit reference when the event belongs to a protected audit class. Event classes cover desired changes, plans, actions, health, policy, recovery, garbage collection, provider state, operator decisions, and general state.

Resume with the exact returned cursor:

```bash
hostwright events --cursor '<returned-cursor>' --limit 100 --output json
```

A cursor binds schema version 1, the exact safe event identifier, and the event's SHA-256. Hostwright resolves the retained event's current SQLite append identity on every read, so a cursor remains usable after authoritative `VACUUM`. If the anchor still exists but its content changed, `HW-EVENT-002` fails closed. If retention removed the anchor, the command returns status `retention-gap`, identifies the earliest and latest retained cursors, and returns the earliest bounded retained page. Clients must record the gap before continuing from `nextCursor`; Hostwright never pretends missing history was delivered.

`beginning` is the only non-opaque cursor sentinel. Invalid, noncanonical, oversized, or unsafe cursor/filter input fails with `HW-EVENT-001` or `HW-EVENT-003`. Cursors contain only validated event identity and digests, never event messages, payloads, paths, credentials, or secrets.

## Watches

`--watch` is a bounded local long poll, not a server or filesystem-event edge:

```bash
hostwright events --watch --timeout 30 --limit 100 --output json
hostwright events --cursor '<returned-cursor>' --watch --timeout 30 --output json
```

Without a cursor, watch first anchors at the latest committed event and waits only for later matching events. With a cursor, it resumes after that exact event. One invocation returns at most one page and exits when it has events, detects a retention gap, reaches the 1-to-300-second timeout, or is cancelled. Synchronous bounded output supplies backpressure: Hostwright does not queue an unbounded stream while a consumer is slow. A timeout is a successful read with status `timeout`; cancellation is `HW-EVENT-004` and leaves no state, file, socket, process, or runtime artifact.

Project, event type, service, and severity filters apply inside the bounded database query. The cursor advances across nonmatching committed rows so repeated filtered watches do not rescan or duplicate them. Event primary-key uniqueness prevents the same external notification identity from producing two semantic rows, and cursor resume never returns an acknowledged row twice.

## Operations and recovery

Event reads never create, migrate, compact, repair, or otherwise mutate the state database. A missing or older database still requires the explicit state migration workflow. Existing v16 events become schema-v1 stream records after the one approved v16→v17 migration without a Gate 12 table or v18 migration. SQLite failures and cursor-integrity failures preserve the original database and return exact local errors.

For planned event retention and compaction, use `hostwright state retention` and confirmation-bound `hostwright state compact`. For operation checkpoint recovery, use `hostwright recovery`. OSLog remains a best-effort local mirror; it is not a replacement cursor or durable watch source. No network listener, persistent API, authentication, RBAC, remote watch, external export, or automatic upload is introduced.

## Cluster events

`hostwright cluster events --output json` reads cluster records from the
selected local state database in durable append order. Use `--limit` and the
returned `nextCursor` for subsequent pages. The JSON response uses
`kind: cluster.events`. Each typed cluster record carries its
`clusterOperationUUID` for correlation across records. Secret delivery and
revocation events carry the secret name only.

Run `hostwright cluster events --node <uuid> --json` through the control
daemon to read the retained records for one enrolled worker. The controller
keeps a separate cursor for each worker, so authorized operators can read
retained events while the worker is offline. The response identifies the worker
and reports a retention gap if the supplied cursor can no longer be resumed.
Current peers carry the authenticated link's operation UUID in the event stream
marker, request body frame, and reply frame. A link that negotiated
`hostwright-cluster-link/2` requires traced replies. With an older peer, the
controller can try an older event format until the link verifies a newer one.
A mismatched trace is refused. A page from a fenced session cannot advance
the retained cursor.

On a traced enrolled link, the opening, signed challenge, proof frame and
acknowledgement carry the link operation UUID. The challenge binds it to a
separate server-generated challenge ID and nonce. Enrollment and receipt
recovery frames use the invitation's operation UUID in both audit trails,
including when a worker retries after losing the receipt. Legacy peers
negotiate the v1 wire format. A traced link rejects untraced openings for
heartbeats, event streams, worker commands and service relays.

Worker secret revocations retain their original operation UUID and secret name
in the remote event view. Secret delivery receipts and signed audit records bind
the lifecycle operation and request UUIDs. The audit digest covers the request
header. Secret value frames never enter that digest or an audit preimage.

The local metrics snapshot projects link latency, bytes transferred, open
streams, heartbeat age, and assignment latency from retained cluster records.
A confirmed cluster Up records the placement decision and each node's planned
assignment under the confirmed operation UUID. The controller and worker record
authenticated planning refusals under the preview operation UUID, with the
affected worker and a bounded reason code.
The signed controller and worker audit trails correlate remote Up, Down, and
fenced drain planning attempts by operation UUID, request ID, and request digest.
Confirmed execution keeps the same operation UUID and uses a fresh request ID
for each attempt, including after a lost reply.
For a confirmed assignment, the controller records the time spent obtaining
and checking the worker's final receipt. Interrupted attempts leave the
completion event unset. Exact retries keep any previously verified completion.
Drain audits and receipts carry the operation UUID of the source stop, retained
peer, or destination start. The audit identifies each retry separately.
Traced lifecycle planning, execution, and Run openings repeat the operation
UUID from the request and reply. The worker verifies the opening UUID before
planning or executing. Run retries reuse the operation UUID and use a new
request UUID.
Enrolled rolling updates record planning, preparation, execution, and expiry
checks on both nodes. Each send has its own request UUID, including retries
that keep the confirmed permit and operation UUID.
Traced rollout openings use the observation operation for planning and
preparation, and the permit operation for execution and expiry. Replica
status, logs, and exec use the operation bound to the request target.
Worker event pages with records, retention gaps, and integrity refusals
carry matching operation UUIDs, request IDs, and request digests in the
controller and worker audit trails. The controller records receipt on the
current enrolled link before importing the page. When a reply is unavailable,
the controller records an unconfirmed request using the same operation UUID,
request UUID, and digest as a page the worker may already have prepared.
A reply refused during import is also recorded as unconfirmed, and its cursor
does not advance. Successful empty polls remain in the background without a
signed audit entry.
Readiness collection and delivery reuse the workload operation UUID and record
the request digest in both audit trails. A report for a different operation
cannot satisfy a dependency.
Traced readiness, gateway updates, and accepted-generation queries also check
that their opening UUID matches the request before a handler runs.
Traced secret staging and installation match the opening UUID against the
assignment operation before authorizing delivery. The same UUID binds the
ready receipt, the value frame, and the installed receipt. The audit records
exclude the value.
Gateway readiness publication also correlates both audit trails with the
assignment operation UUID and canonical request digest. The controller
rechecks current authorization after recording the acknowledgment before
returning success.
An authenticated heartbeat samples application payload bytes and open streams.
Traced capacity requests and responses carry the signed session's
`clusterOperationUUID`. During upgrades, the controller can read an older
heartbeat format. Capacity from a peer without an authenticated release is
available for observation.
The same UUID identifies that link's events in the controller and worker ledgers.
The worker records each completed capacity reply. The controller records
its measured samples with the counters.
The controller also uses it for roster condition changes caused by an accepted
heartbeat. A condition change caused by a local timeout has its own operation UUID.
Image preparation carries its operation UUID in the stream selector, its
acknowledgment, and both request and reply bodies. Older workers can use the
legacy selector if the traced selector receives no acknowledgment before any
image request is sent. After a worker acknowledges tracing, the controller
continues to require it on that link.
Control-to-worker service streams also bind their selector and acknowledgment
to the assignment operation UUID. The request and signed audit trails keep that
operation UUID and the individual request UUID. The controller applies the
same compatibility rule independently for this stream type. A worker opening
a relay uses its source assignment operation for the selector and the paired
relay audits. The controller's downstream service open and the relay receipt
use the destination assignment operation, which can differ after reassignment.
After a traced open, every tunnel payload frame carries the operation UUID of
its hop. Payload-frame UUIDs are excluded from application byte counters. Reads keep
their byte-stream behavior, and either peer can finish sending independently.
Peers that use the legacy selector continue exchanging raw tunnel bytes.
For controller recovery, `cluster.link.restore-inventory` pairs the worker's
inventory read with the controller's accepted receipt using the recovery UUID.
The traced restore selector and acknowledgment carry the same recovery UUID
as the request and reply. The reply must also match the exact request nonce
and inventory scope.
Each ledger records one event per worker and recovery without listing workloads.
The signed audit trails also use the same request nonce and canonical request
digest to distinguish attempts within one recovery.
For worker removal, the signed trails share the removal UUID, authenticated
connection UUID, and intent digest. Acknowledgment means the reset was staged.
The worker records completion separately after cleanup.
Traced removal openings carry the removal UUID. Run-proof acknowledgments
also carry that UUID alongside the digest of the exact proof, including on a
cleanup-only reconnect.
Rotation preparation carries the authenticated connection's operation UUID.
Staging and confirmation instead use the saved rotation UUID. Each traced
selector and acknowledgment matches the UUID in its request and reply.
Enrollment and rejoin audit entries share an invitation correlation ID, a
challenge-derived attempt ID, and an offer digest. Each peer records the
membership event's operation UUID and the digest of the same receipt. The
worker records installation after committing membership. The controller
records acknowledgment after the worker confirms installation.
The records exclude the invitation secret and its consume or recovery proof.

For an enrolled service open, both audit trails record the assignment operation
UUID and the digest of the canonical open request. An unsuccessful attempt
remains unconfirmed on the side that could not verify the open. After its
audit write, the worker rechecks the enrolled controller before opening the
endpoint. The controller checks current authority again before returning
the stream.
The source worker and controller audit a relay open under the source assignment
operation UUID and the digest of its request. The destination service open
uses the same request UUID and the destination assignment operation UUID.
The relay receipt carries the destination operation UUID for tunnel open and
close events on the source gateway, controller relay, and destination worker.
Retention and integrity notices carry the UUID of the authenticated link that
reported the problem in both local ledgers. The worker records one notice per
link and cursor. The controller keeps the first notice for that worker and cursor.
Retained event requests and replies carry the same link UUID. An older worker
can still serve event pages using the original wire format.
When the controller retires a link, its disconnect record includes any payload
bytes exchanged since the last sample. A new connection clears the previous
link's open-stream sample, even if the previous link has no disconnect record.
Restarting the control daemon clears all previous open-stream samples and keeps
the retained byte totals and timing history.
The metrics omit node and operation labels.

Assignment planning replies, readiness acknowledgments, generation lookup
replies, and rolling update replies carry the lifecycle operation UUID. The
controller checks it alongside the request UUID before accepting the reply.
Run the same development build on both endpoints for these assignment exchanges.
`cluster.assignment.replica-replaced` records a verified rolling replacement.
The controller and worker events carry the same `clusterOperationUUID` and
`rolloutPermitUUID`, which identifies the particular replacement within the operation.
A worker resuming a persisted `up` records signed acceptance before applying
local changes. Each recovery attempt records its outcome under the original
assignment operation UUID, with a separate request UUID for the attempt.
An offline worker restart records signed acceptance under the assignment
operation UUID before it claims the local restart reservation. The request
digest binds the assignment, resource UUID and generation, instance fence,
and observed init exit. The worker claims the reservation after the helper
inventory preflight. A preflight failure leaves the reservation available
for the next reconciliation. After a lost helper reply, current inventory
must verify the expected running successor. The worker checks that the
restart claim and its authority are still current before recording success.
Credential rotations use the rotation UUID as the `clusterOperationUUID`.
The controller records its roster update, and the worker records promotion
of its new credentials. Both events use `cluster.node.certificate-rotated`.
Signed audit records pair each rotation request with its request UUID and digest.
Preparation uses the authenticated link UUID, while staging and confirmation
use the rotation UUID.
Join and rejoin events correlate a committed membership on both nodes using
the cluster, worker, authority generation, and membership epoch. The events
omit invitation tokens and their identifiers.
