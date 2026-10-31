# Phase 3E: one-time real Windows telemetry delivery — approval plan

> Historical v1 description/results. The local [release candidate v2 review](PHASE3E_RC_V2_REVIEW.md)
> supersedes code hashes, approval scope, mount comparisons and whole-run deadline.
> No live approval is granted by either version.

Status: **implementation prepared with synthetic tests; no live approval or execution**. Real collection and all AWS
transmission remain disabled. This document authorizes no event reads, AWS calls,
gate changes, deployment, push, Windows changes or legacy-state migration.

## Reviewed evidence and execution prerequisites

The local baseline is Phase 3D commit
`65a9941b82b57489e388afde38d99442a07f69af`. Reviewed:

- [Phase 3D integration and migration audit](PHASE3D_METADATA_INTEGRATION.md),
  the native metadata helper, Python staging/outbox and managed SSM sender.
- [Ingestor](../services/log-ingestor/main.py), database initialization and
  migration 002, [recorded deployment](PHASE3_WINDOWS_COLLECTOR.md), and
  [Grafana dashboard](../observability/grafana/dashboards/platform-lab.json).
- Local Git comparison confirms the ingestion implementation, schema and dashboard
  have no differences from recorded deployed revision
  `be5fd6dec0cb85f9f3199944a45f0390b12b982c`. This is **recorded evidence**, not a
  fresh verification of AWS. The last recorded database contained seven rows.

No remote verification was performed to prepare this plan. No API, schema,
dashboard, IAM, security-group, Terraform or service change is proposed.

**Do not run the existing Phase 3B CLI for this trial.** It defaults to 20 records,
starts at historical `oldest`, and captures before establishing delivery readiness.
It does not implement the trial-wide one-read/deadline/replay safeguards below.

A dedicated Phase 3E driver has been prepared; see the
[implementation review](PHASE3E_IMPLEMENTATION_REVIEW.md). It must be reviewed with an exact
SHA-256 and fabricated-event tests. It must reuse the Phase 3D selectors, UTC and
bookmark conversion, normalization, atomic staging, outbox, destination binding
and SSM ownership checks. Required additional guards: hard ten-record budget,
fixed initial time window, one capture, persisted capture-started latch, delivery
preflight before capture, exact payload allowlist, bounded duplicate submission,
deadline and unconditional cleanup. This document does not authorize that driver.
Live approval must cover the reviewed driver/hash and the data contract below;
approval of this document alone must not cause an unreviewed script to run.

## Exact sample and state boundaries

One manual run on this Windows workstation, under the existing non-elevated
identity. Local Security channel; provider Microsoft-Windows-Security-Auditing.
One query with exactly these eligible records:

| ID | Eligibility | Delivery mapping |
| --- | --- | --- |
| 4624 | LogonType 2, 7, 10 or 11 | windows.logon_success / INFO |
| 4625 | Any LogonType | windows.logon_failure / WARNING |
| 4688 | Process creation, no EventData requested | windows.process_created / INFO |

Set UTC cutoff `T0` immediately before capture, after remote preflights. Query
only timestamps from `T0 - 24 hours` through `T0`, inclusive. Apply provider,
IDs, the time interval and 4624 logon types **inside the query**. Read the oldest
eligible records in that fixed interval first, ascending by record ID, using
`ReverseDirection=false` and `BatchSize=1`.

The entire run returns/materializes **at most ten EventRecord objects total**,
shared across all three IDs, with no per-ID quota. Stop after the tenth returned
record or end-of-results; no eleventh probe, extra anchor read, older-history
fallback or second query. The log engine can search entries to evaluate filters;
the cap covers returned records, not internal index/filter evaluation. Fewer than
ten, missing IDs and zero results are valid; zero is an inconclusive delivery
trial, not permission to generate events or expand the sample.

This fixed recent window is an explicitly proposed initial bootstrap boundary
for this isolated trial, not a change to the production collector's history policy.
Validate each selected timestamp against the fixed interval, using the existing
local-to-UTC conversion and seven-digit precision. Retain downstream ID/logon-type
filtering as defense in depth. Do not generate logins, launch test workloads,
modify auditing, elevate, or change Event Log Readers membership/ACLs.

Use a new, exclusively created directory under
`%LOCALAPPDATA%\PlatformEngineeringLab\phase3e\<random-run-id>` with an exclusive
collector lock. Require a nonexistent run directory and empty new outbox; never
open, copy, relabel or migrate a legacy database. Check that existing inherited
access is limited to the operator and approved system/admin principals; stop on
unsafe access rather than changing ACLs. Do not use cloud-synced storage.

Use policy `windows-security-3d-real-metadata-v1`, a stable nonidentifying assigned
host alias, and a newly assigned trial generation such as `phase3e-<random-id>`
(within the existing lowercase/48-character limits). A new generation labels this
fresh trial, not a reset/replacement of another collector stream. Bind delivery
to `ssm:598387452073:us-east-2:i-0ae38585502b57a05:8002` before staging.

Persist `capture_started` before opening the source and `capture_complete` only
after atomic staging. Any process interruption stops the trial: do not capture
again in this or a replacement directory. Subsequent recovery, if approved,
drains only this same durable outbox with its original IDs/payloads. Never call
native resume merely to demonstrate restart: that would read an additional anchor.

## Data collection, egress and retention contract

Only provider, channel, event ID, record ID, TimeCreated, and LogonType for
4624/4625 are selected. Bookmark metadata comes from the .NET serialization
interface. No full Event XML, rendered messages, computer names, account names,
domains/SIDs, event IPs/ports, executable paths, process IDs, logon IDs or command
lines are requested. No transcript, native stdout capture file or raw-event log.

The following table is the **complete application event payload leaving Windows**
for each accepted record, through one-object `POST /events` requests:

| JSON field | Exact value/construction | PostgreSQL storage |
| --- | --- | --- |
| source_event_id | `winsec:v1:` plus lowercase SHA-256 described below | Nullable TEXT source_event_id, unique constraint; populated for every trial event |
| timestamp | Event TimeCreated converted to UTC, truncated to six fractional digits using existing normalization | event_time TIMESTAMPTZ |
| service | Literal `windows-security-collector` | service TEXT |
| event_type | One of the three fixed mappings above | event_type TEXT |
| severity | INFO or WARNING as above | severity TEXT |
| source_ip | JSON null, never the event's IP | source_ip INET, SQL NULL |
| username | JSON null, never an account name | username TEXT, SQL NULL |
| message | `Windows Security event <4624|4625|4688>; source_event_key=<64-hex-key>` | message TEXT |

The key is the unchanged Phase 3D algorithm: compact JSON array
`[host_alias,generation,"Security"]`, followed by `:` and decimal EventRecordID,
SHA-256 encoded as lowercase hex. The aliases/generation, record ID and channel
are **not sent separately**. This is a stable pseudonymous correlation identifier,
not a guarantee of anonymity; timestamps and types reveal activity.

PostgreSQL also stores `raw_event JSONB`, which is the API's normalized copy of
these eight redacted fields, **not Windows XML**. Its timestamp may use canonical
`+00:00` representation. The database adds `id` (BIGINT identity) and `created_at`
(TIMESTAMPTZ server insertion time). These are generated in AWS. The response
contains stored status, database ID, service, event type, severity and matching
source_event_id. Identical content/ID must return the original database ID;
different content under the same ID returns 409. There is no bulk endpoint.

Local durable storage retains the exact redacted delivery payload, queue state,
attempt counts, receipt, opaque source ID, source stream alias/generation/channel,
numeric checkpoint, bookmark and versioned selected-metadata SHA-256 anchor.
The seven-digit timestamp and LogonType can contribute to the anchor but are not
stored as extra event columns or transmitted independently. All selectors/event
handles and transient selected values are disposed/released after staging. Protect
the local state because it still contains activity metadata. Existing state is
neither inspected for event details nor modified by this trial.

Operational traffic is separate from the event JSON: AWS identity/SSM requests,
session/instance/account identifiers, client network source addresses and standard
AWS audit/session records necessarily exist. Event redaction does not suppress
AWS service audit metadata. Never print credentials, tokens, environment files,
HTTP bodies or AWS exception bodies. Remote verification sends only approved
source IDs/query parameters and returns counts, flags and digests.

## What Grafana will show

The existing dashboard uses Prometheus only. It has no PostgreSQL datasource or
event table. Do not add either during this trial.

- Ingestor request rate and mean response latency may rise as `/events` is called;
  a duplicate POST also contributes to HTTP metrics without inserting a row.
- Application scrape availability should remain UP with fresh 15-second scrapes.
  Five-minute rate windows can dilute this small sample; visibility is not assured.
- The configured HTTP error-rate panel is for EventFlow, not a per-event ingestion
  validator. EventFlow should otherwise be unchanged. Operational endpoints are
  excluded from the application rate panels.
- No individual event timestamps, source IDs, 4624/4625/4688 records, logon types,
  usernames, IPs or command lines appear in existing panels. Grafana metrics do not
  prove durable receipt or ten unique database inserts; PostgreSQL/ACK checks do.

## Future execution sequence — only after explicit approval

1. **Local checks, before source/AWS access.** Verify the approved driver and helper
   hashes against commit 65a9941; rerun fabricated regressions. Verify Windows token
   has enabled SID S-1-5-32-573 and is not administrator-elevated, without returning
   an identity name. Check the fresh directory, alias/generation, fixed query,
   capture latch, budgets and no existing collector process targeting this trial.
   No gate is changed in committed files. Any approved enabling must be limited
   to this reviewed one-shot process, with no reusable enabled checkout or task.

2. **AWS/read-only preflight, before any Windows read.** Under the existing
   `platform-lab` profile, verify account 598387452073, region us-east-2, target
   i-0ae38585502b57a05, SSM managed/online status and recorded deployment revision.
   Verify existing services/images/IDs/start times/restart counts/mounts and health
   without dumping container environments. Open a managed
   `AWS-StartPortForwardingSession` to remote loopback port 8002, using an unoccupied
   local loopback port and verified child-process listener ownership. Do not attach
   to another listener, use a public endpoint, open a security-group port or fall
   back to direct HTTP. Repeat ownership/liveness checks before every request.
   The ingestor has no application authentication; the private tunnel/trusted
   local account is the access boundary. Check `/health` and `/ready` status and
   `capabilities.source_event_id == "v1"`; suppress error bodies.

3. **Database/recovery baseline.** Via the existing authenticated SSM remote-command
   path, run read-only SQL in a consistent snapshot with UTC, statement timeout
   and `ON_ERROR_STOP`; use the remote service's existing credentials internally,
   never expose `.env` or open PostgreSQL publicly. Record schema/constraint flags,
   total count, all preexisting row IDs and digests of every column, sequence
   value, and the service baseline. The latest historical expectation is seven
   rows (IDs 1, 2, 3, 6, 10, 12, 13) at deployed be5fd6d. A different current state
   stops for baseline review; do not overwrite history or require an old four-row
   snapshot. Do not execute `verify_phase3.py capture/compare/accept`: those paths
   hard-code the superseded four-row baseline and can POST synthetic content.
   Its digest approach (`md5(to_jsonb(row)::text)` under fixed UTC) may be reused
   for equality checking, not as an authenticity proof. Require the valid immediate
   source_event_id unique constraint and compatible schema. Verify that a current
   approved encrypted recovery point covers this baseline; historical two/four-row
   archives are insufficient. If missing, stop for a separately approved backup
   procedure; do not take or restore a broad database dump implicitly. Keep a quiet
   ingestion window by operator coordination; do not stop services automatically.

4. **Single capture and atomic stage.** After all preflights, freeze T0, write the
   capture latch and make one bounded metadata query. Reuse `stage_metadata_batch`
   to atomically persist payloads, capture checkpoint and matching native bookmark
   and anchor. Verify cursor/checkpoint agreement and queued count `N <= 10`.
   Record counts per ID and fixed validation statuses only. No source resume or
   second capture after success, validation failure, timeout or crash. Zero events
   ends the trial without any POST. There is no requirement to sample every ID.

5. **Pre-send allowlist and baseline recheck.** Let K be the exact opaque source-ID
   set in the fresh outbox. Validate all eight payload fields/types, null privacy
   fields, type/severity mapping and generated-message format before any POST.
   Do not render the payloads. Require `|K| = N`, at most ten, and all K absent in
   PostgreSQL. Recheck the captured baseline immediately before delivery; unexpected
   changes stop before sending. Bind every acknowledgement to its original source
   ID and positive database ID. K is a protected reconciliation manifest, not a
   field to print or a new API field.

6. **Bounded delivery and duplicate proof.** Send only saved payloads through
   `SsmSender(..., allow_real=True)`, retaining existing capability/ACK checks,
   byte bounds, durable states, backoff and at most five POST attempts per key.
   Delivery gets at most 60 seconds from the first POST, at most 50 POST attempts
   total (including a duplicate proof), one active request, and a per-request
   timeout no greater than ten seconds or the remaining deadline. Check the
   deadline before each send; the existing unwrapped `drain()` loop alone does not
   enforce a hard deadline within a flush. Retrying the same saved ID/content is
   allowed within those budgets; capturing replacement events is not.
   After all N ACKs, if a saved key has an unused attempt and time remains, POST
   exactly one identical saved payload again. Count it in both budgets; require
   its original database ID and unchanged row digest/count. Never mark ACKed rows
   pending or change payloads to force this check. If no budget remains, stop with
   duplicate-proof incomplete rather than extending the run. Do not deliberately
   induce timeouts, send conflicting/invalid payloads, or create synthetic records.

7. **Post-send verification and stop.** Use the exact K set for read-only SQL,
   without returning per-event data. Require N unique rows for K, one row per key,
   all source_ip/username SQL NULL, all raw_event privacy fields JSON null, exactly
   the eight allowed JSONB keys, fixed service/messages/type/severity and matching
   redacted payload digests. Compare server-canonical representations under UTC
   (not serialized JSON formatting) and verify ACK/database-ID equality. Require
   total rows `baseline + N`; every baseline row/digest and schema is unchanged.
   Sequence values may increase on duplicate attempts; never reset them or infer
   duplicates from sequence gaps. Check unchanged service identity/health and fresh
   Prometheus scrapes, using read-only remote access or separate short-lived SSM
   forwards for existing loopback 9090/3000 if approved. No new listeners/resources.
   Report only per-ID read/staged/ACKed/verified counts, duplicate-check pass/fail,
   privacy/baseline/health flags, fixed failure identifiers and completion status.
   Do not include K, row IDs/digests, payloads, bookmarks or individual timestamps
   in the summary; keep necessary reconciliation artifacts in protected storage.

## Explicit stop conditions

Stop on any hash/revision/target/baseline mismatch; absent recovery point; legacy,
nonempty or unsafe state path; active competing producer; token/elevation failure;
malformed metadata or bookmark; unexpected provider/channel/ID/logon/time;
over-limit attempt; cursor/checkpoint inconsistency; stale/absent anchor; denied
access; tunnel death/non-owned/public listener; unavailable readiness/capability;
payload allowlist violation; unexpected existing K; 409/422/permanent rejection;
retry/deadline exhaustion; ACK/receipt mismatch; privacy failure; unexpected DB
changes, count growth or service degradation. Classify only with fixed codes such
as `preflight_failed`, `baseline_changed`, `source_validation_failed`,
`delivery_blocked`, `delivery_uncertain`, `privacy_failed`, `verification_failed`.

Never fix an issue by elevating, changing Windows/AWS configuration, rotating a
generation, using another fresh directory, disabling redaction, ignoring a failed
check or opening a replacement tunnel and continuing automatically. Partial
delivery is a stopped/partial result, not success or permission to sample more.

## Cleanup, rollback and retained evidence

In an unconditional finally path, stop sending, dispose the source/selector/event
handles, close SQLite, terminate only this run's managed SSM sessions/process
groups, and verify their local listeners are gone. Termination of an already
opened session remains permitted during cleanup; drop any process-scoped gate
authorization only after cleanup, then exit. If session termination fails, stop
and report its protected identifier for operator reconciliation; do not declare
cleanup complete. Committed gates remain false and no scheduler/service is added.

Keep the isolated state and protected manifest until delivery/baseline checks and
operator review are complete. Preserve pending/unknown/blocked payloads, original
IDs, attempt budgets, ACK receipts and cursor exactly for later reconciliation.
Do not automatically drain on restart, delete state or rerun capture. On success,
retain evidence in approved protected local storage; deleting it requires a later
explicit retention decision. No legacy state is part of cleanup.

There is no application/schema deployment to roll back. Stopping the client and
closing tunnels stops further writes, but **cannot undo rows already committed**.
Default is to retain the N redacted validation rows. Any later deletion needs
separate approval and a transaction restricted to verified K plus original receipts
and unchanged payload digests; preserve all baseline rows. Do not TRUNCATE, reset
sequences, drop migration 002, delete by service/time alone, restore a historical
database, prune unrelated SSM sessions, or claim a full-database restore is routine
cleanup. Prometheus request history and AWS audit records will remain even if
application rows are later deleted.

## Approval boundary

The requested future approval must explicitly name the reviewed one-shot driver
and hash, the ten-record/fixed-window scope, the eight-field AWS payload and
PostgreSQL retention, fresh-state identity/path, target account/region/instance,
private SSM and read-only baseline/reconciliation checks, bounded retry/duplicate
proof, and cleanup/retention policy. No broad grant for continuous collection,
legacy migration, deployment, permissions changes or further real-event reads is
implied. **All gates remain off; stop here for review.**
