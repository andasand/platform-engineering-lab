# Phase 3E controlled-release audit

> Historical v1 description/results. The local [release candidate v2 review](PHASE3E_RC_V2_REVIEW.md)
> supersedes code hashes, approval scope, mount comparisons and whole-run deadline.
> No live approval is granted by either version.

Scope: current tracked files and all Phase 3E release candidates; static review
against the execution plan, focused failure regressions and complete synthetic
suites. This audit grants no live authorization. No AWS contact, Windows Security
read, gate activation, settings change, push or deployment was performed.

## Findings corrected before release

1. **Adapter-level preflight enforcement:** the CLI already ordered preflights
   correctly, but direct use of the live adapter could attempt capture without
   its own preflight latch. Capture now also requires successful identity,
   baseline and recovery preflight. A failed recheck or cleanup revokes the latch.
   The single-use capture guard remains in place.
2. **Fail-closed cleanup:** a failed listener probe was previously ignored, and
   the port could be missed if tunnel opening failed after reserving it. Cleanup
   now checks the reserved port even after failed opening, requires connection
   refusal, rejects timeouts/access errors, and retains failed session/port/command
   identifiers only in protected local reconciliation evidence. Cleanup continues
   across interruptions and cannot report success when SQLite closing fails.
3. **Whole-request deadline:** socket inactivity timeouts alone could permit a
   slowly trickling response to outlive the request budget. Deadline-aware HTTP
   requests now cancel only their owned connection at the remaining request/run
   deadline. A local slow-response regression verifies termination; ordinary
   transport behavior is preserved when no deadline provider is supplied.

All identified release blockers were corrected and regression-tested. The approved
one-shot sampler's field scope and all three production gate defaults are unchanged.

## Boundary audit

| Area | Evidence and outcome |
| --- | --- |
| Ten-event cap | Native single query, BatchSize 1, forward order, ten loop iterations; no eleventh probe, bookmark anchor or fallback. Python rejects over-limit responses. Tests cover zero, one, exactly ten and eleven available/returned records. |
| Filtering/privacy | Provider/Security channel, IDs 4624/4625/4688, fixed 24-hour interval and 4624 types 2/7/10/11. No EventData for 4688. Exact eight-field redacted payload, null IP/username and generated messages checked before each POST; database verification checks the canonical payload. No full XML acquisition. |
| Preflight order | Gates, pinned approval/code, token/ACL, fresh state, account/profile/region/instance, private listener, health/capability, deployment/schema/rows, recovery checks precede capture. Adapter latch adds defense in depth. |
| Durable capture latch | FULL-synchronous SQLite capture-started commit precedes native launch. Capture-complete follows atomic stage/checkpoint/bookmark commit. Existing directories and interrupted runs cannot be reopened by this runner; no automatic recapture or new state directory fallback. |
| Delivery budget | Five attempts/key, fifty POST attempts total including one exact-body duplicate proof; durable POST ledger before sends. Retries use saved outbox payloads and original IDs. Monotonic delivery deadline and owned HTTP cancellation; ACK mismatch, uncertain/permanent failure and exhaustion stop safely. |
| Destination | Pinned approval tuple, STS account/SSM target checks, immutable source-code hash inventory, owned private loopback forwarding, per-request tunnel liveness and per-POST outbox destination binding. No direct/public fallback. |
| Cleanup | Unconditional owned-command/session/process cleanup; fail-closed port checks and retained recovery identifiers. No unrelated sessions, legacy queues, application rows, services or identity sequences removed or reset. |
| Safety gates | Python declarations/runtime defaults and PowerShell initialization reviewed: REAL_COLLECTION_APPROVED=False, AWS_TRANSMISSION_APPROVED=False and Phase3BRealCollectionApproved=$false. No runner code sets them true; CLI/manifest cannot override them. |

## Validation and sensitive-data review

- Complete local Python suite: **104 passed**, including disposable PostgreSQL/API,
  slow-response deadline, fabricated telemetry, lost ACK/replay, interruption,
  preflight, state and cleanup cases; no skips.
- Complete PowerShell synthetic suites: **1,020 assertions passed** (Phase 3C v2:
  97; v3: 122; Phase 3D: 643; Phase 3E: 158). Native boundaries are mocked; parsing,
  bookmark objects and fabricated ACL descriptors require no Event Log read.
- Python compilation, shell syntax, PowerShell parsing and Git whitespace checks
  pass. The existing Starlette/httpx deprecation warning remains non-failing.
- Current tracked files and release candidates were scanned for private-key
  material, AWS/OpenAI/GitHub credential patterns, JWT/bearer literals, credential
  URLs and accidentally included state/key/event-log artifacts. No such findings.
  No ignored credentials, state databases or history were imported into the commit.
- Event XML occurrences were manually reconciled to explicitly synthetic fixtures
  and fabricated/negative tests. The two checked-in collector fixtures declare
  synthetic provenance. Their canary strings and documentation IPs are intentional
  redaction-test inputs, not sampled Windows data.
- Code hashes and the intentionally non-runnable approval template were refreshed
  after audit corrections. Template quiet-window, encryption and restore approvals
  remain false. Pattern scanning is an audit aid, not a proof about arbitrary
  unknown secret formats or files outside the reviewed current checkout.

## Remaining live-execution prerequisites

1. Explicit approval of the exact code/helper hashes and completed approval-file
   SHA-256, ten-event data scope, assigned alias/generation and fresh protected path.
2. Separately authorized current AWS/read-only baseline and destination verification,
   quiet ingestion window, and approved encrypted recovery/restore evidence bound
   to the same canonical SHA-256 baseline. Historical snapshots are not substitutes.
3. Explicit review/approval of any activation mechanism for all existing gates,
   with resulting hashes re-reviewed. No activation mechanism is provided here.
4. Controlled runtime validation of native Windows ACL/ownership, WES query and SSM
   lifecycle behavior. Synthetic success does not establish live platform behavior.
5. Agreed retention/reconciliation of already committed rows, pending outbox data,
   receipts, bookmarks, operational metrics and AWS audit records. No automatic
   delete, migration, resumed capture, push or deployment is authorized.
