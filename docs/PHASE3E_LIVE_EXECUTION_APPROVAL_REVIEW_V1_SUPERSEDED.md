# Phase 3E final live-execution approval manifest — review only

**Execution remains blocked. This preparation grants no live approval.**
The [manifest](PHASE3E_LIVE_EXECUTION_APPROVAL_MANIFEST.json) pins source commit
`82f06e4efe087f8cc82ad582c16994651dae7035`, all eleven execution-file SHA-256
values, destination, recovery evidence, data contract, budgets and stop conditions.
All eleven files and the three requested review documents match that commit.
All three safety gates remain false. No execution code was edited.

The protected runner-approval candidate path and SHA-256 are recorded in the
manifest. It contains the exact proposed Windows child path, assigned proposed
alias/generation and original baseline. Its `quiet_window_confirmed` remains
false. **It is not runnable approval**, and neither it nor the review manifest
overrides gates. The candidate and original inspection are in `/tmp`; preserve
reviewed evidence in approved protected storage before any later execution. Any
relocation or content change requires a new reviewed file hash.

## Recovery and database binding

The encrypted checkpoint is outside Git, off-instance, under
`/home/bigshadow1008/.local/share/platform-lab-backups/20261030T225038Z-33e98a29`.
Archive SHA-256:

`1f058b627c4cc4e758a5a0112f8ef9ea704bd1ce76dc31fea61c49087ae5ff9a`

Local verification checked archive bytes against the sidecar, VERIFICATION.json
and restore-evidence.json; checked the authenticated AES-256-GCM CMS format;
pinned the exact verification/evidence file hashes; checked recorded restore,
checksum, tamper-rejection and cleanup flags; and checked baseline consistency.
Directory/file modes are 0700/0600. No backup decryption or restore was repeated
during manifest preparation; those results are the previously completed recovery
checkpoint, not a newly asserted restore.

The approved original baseline digest is
`6ea1fb8ed94408d765f9485825ffc260efaeea35e48193f6e3a1977b4a131926`.
Database `data_engineering`, role `pipeline_user`, seven complete row fingerprints,
schema/constraint/index fingerprint and recorded sequence 20 match the checkpoint.
The exact protected evidence paths/hashes are pinned in the manifest. Row contents
and credentials are not copied into this review. Evidence checksums bind reviewed
bytes; unsigned local JSON is not independent proof of authenticity.

Target: profile `platform-lab`, account `598387452073`, region `us-east-2`, instance
`i-0ae38585502b57a05`, existing private SSM forwarding to loopback port 8002.
Deployed revision and API checksum are pinned separately from the collector commit.
These are historical verified facts, **not a current AWS check**. Repeat the
approved identity, destination, API/health, database and recovery preflights before
any capture, then recheck the baseline and absence of proposed keys before sending.

## One-capture approval scope

One non-elevated native Windows process; one Security query; at most **10 events
total** across 4624, 4625 and 4688. For 4624, only logon types 2, 7, 10 and 11.
Freeze UTC cutoff after successful preflights; use its preceding 24 hours,
inclusive, with oldest eligible record first and native BatchSize 1. There is no
eleventh probe, anchor read, second query, fallback or recapture. Zero events is
inconclusive and results in zero POSTs. Do not generate activity to fill a sample.

Only these eight application fields leave Windows:

| Field | Value |
| --- | --- |
| source_event_id | `winsec:v1:` plus the existing pseudonymous SHA-256 stream/record key |
| timestamp | Event time converted to UTC and truncated to six fractional digits |
| service | `windows-security-collector` |
| event_type | `windows.logon_success`, `windows.logon_failure` or `windows.process_created` |
| severity | INFO for 4624/4688; WARNING for 4625 |
| source_ip | JSON null |
| username | JSON null |
| message | Generated `Windows Security event <ID>; source_event_key=<64-hex-key>` |

No identities, event IPs, command lines, rendered event messages or full event XML
are selected. Record ID, channel, alias/generation, bookmark and logon type are
not sent as separate event fields. Timestamps/types and pseudonymous correlation
keys still reveal activity. AWS/SSM operational traffic and audit network metadata
are separate from this application allowlist.

PostgreSQL stores the mapped fields, a JSONB copy of precisely that redacted
payload, and server-generated ID/insertion time. IP and username columns remain
SQL NULL. Existing Grafana panels show Prometheus request rate/latency and scrape
health only; no individual events or PostgreSQL datasource is added.

Delivery uses original durable-outbox bodies/keys: at most five attempts per key
(four retries), fifty POSTs overall including one identical duplicate proof,
one request at a time, sixty seconds from the first POST, and request timeouts no
greater than ten seconds or the remaining deadline. The duplicate must return the
original receipt without changing row count/digests. No budget extension is allowed.
Native subprocess timeout is 45 seconds; native reads wait at most two seconds
each, ten calls maximum. The manifest records AWS/SSM/SQL timeouts separately.
**There is no whole-trial wall-clock deadline**: preflight, reconciliation and
cleanup may extend beyond the delivery deadline. Approve that distinction or
request a separately reviewed watchdog implementation.

Retain protected local state/outbox, original keys, receipts, checkpoint/bookmark,
trial and POST ledger until reconciliation and a later explicit retention
decision. Retain the seven baseline rows and N redacted trial rows by default;
there is no automatic TTL/deletion. Existing metrics/AWS audit retention settings
are unchanged and their exact durations were not reverified. Recovery artifacts
and keys remain under existing protected retention. No automatic restart/drain,
state deletion, database restore, sequence reset or row removal is cleanup.

Stop on any code/approval/recovery/destination/baseline mismatch, unsafe/existing
state, token/elevation/permission failure, unavailable or unhealthy destination,
privacy/source/bookmark/cursor failure, over-limit result, unexpected keys or
concurrent ingestion, invalid ACK/permanent rejection, unknown/blocked delivery,
budget/deadline exhaustion, incomplete duplicate proof, interruption, failed
reconciliation or cleanup. Report aggregate counts and fixed rule/status identifiers
only. Always clean up owned commands/tunnels/processes and close local handles;
retain durable state and protected reconciliation evidence after partial delivery.

## Blocking findings and precise approvals still required

1. **Mount ordering must be resolved through separate code/evidence review.** The
   pinned runner compares Docker mount arrays by order. An order-only permutation
   reproduces unequal baseline/service hashes without a configuration change;
   that variation occurred in the recorded inspections. It can stop before capture
   or after partial delivery. Approve preparation/review of deterministic mount
   canonicalization across comparisons, synthetic regressions, resulting commit/
   hashes and an explicit canonical recovery-binding procedure. The diagnostic
   normalized digest is not a replacement for approved original recovery evidence.
   No correction or comparison bypass was made here.
2. **Approve the activation mechanism and resulting hashes.** None exists in the
   pinned runner. All three gates need separately reviewed one-shot process-scoped
   authorization and teardown, with committed defaults preserved. A manifest or
   CLI argument cannot enable them. No reusable enabled checkout or task is allowed.
3. **Approve state-parent provisioning separately.** A read-only Windows environment
   and path probe found `%LOCALAPPDATA%\PlatformEngineeringLab\phase3e` absent.
   The runner requires it to preexist. No directory was created. Approve an exact
   provisioning/ownership/DACL procedure, then verify native token, safe inheritance,
   no reparse/cloud-sync path, and the proposed nonexistent absolute child path,
   alias and generation in the protected candidate. Never reuse legacy state.
4. **Confirm the quiet window and fresh remote preflight.** Approve the exact AWS
   target/private SSM access, read-only database/recovery/service verification and
   no competing producer. The existing recovery directory is reachable through
   Windows UNC, but exact archive/evidence bytes and accessibility must be checked
   under the actual Windows runner identity. Relocation requires new approved paths
   and approval-file hash. Historical evidence cannot waive a changed baseline.
5. **Approve data scope, delivery and retention explicitly.** Authorize the one
   capture/ten-event restriction, eight-field egress and PostgreSQL storage, bounded
   retry/duplicate policy, deadline scope, aggregate reporting, retained state/rows
   and operational audit data, and owned-resource cleanup. Stopping cannot undo
   committed rows. Later deletion, interrupted-run outbox-only recovery, additional
   capture or production restore requires separate approval.
6. **Approve the final regenerated runtime JSON SHA-256 and instruct one execution.**
   After the blockers are resolved, recheck regressions, final commit/helper hashes,
   exact arguments and evidence, update the quiet-window confirmation, and review
   the complete approval-file hash. The current commit remains the explicitly
   pinned source baseline; any successor must be named and approved, never silently
   substituted. Review approval alone is not an instruction to execute.

Native WES/ACL/SSM behavior remains a controlled runtime validation risk. A hard
kill can leave reconciliation work. The backup/key share a workstation failure
domain; an independently secured recovery-key copy was not verified. The logical
restore did not test a production cutover or monitoring-volume recovery.

## Local preparation checks

Archive/evidence consistency, pinned commit/docs and all eleven code hashes,
disabled gate declarations, permission modes, JSON structure and the fabricated
mount-permutation reproduction passed. The Windows probe used environment/path
reads only. The release audit's 104 Python tests and 1,020 PowerShell assertions
are historical results; complete suites were not rerun for these documentation
artifacts. No AWS contact, Windows Security reads, collector state creation, gate
activation, push or deployment occurred. Stop here for review.
