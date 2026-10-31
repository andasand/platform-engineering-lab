# Phase 3E release candidate v2 — stop for review

Status: local release candidate based on
`82f06e4efe087f8cc82ad582c16994651dae7035`. The current
[manifest](PHASE3E_LIVE_EXECUTION_APPROVAL_MANIFEST.json) and
[code inventory](PHASE3E_CODE_SHA256.json) supersede v1 execution hashes.
Historical v1 artifacts remain under filenames ending in `V1_SUPERSEDED`.
No live execution approval, AWS contact, real Windows reads, gate activation,
Windows directory provisioning, push or deployment occurred.

## Mount equivalence and recovery binding

`canonical_services()` copies each service and sorts only its mount list by the
complete canonical JSON representation. Baseline equality/digests, pre-send checks
and final service verification all use it. Service ordering/identity remains
strict. Every mount field remains significant, including Destination, Source,
Type, Name, Driver, Mode, RW, Propagation, nested options and unknown future fields.
Missing destinations or duplicate destinations fail closed. A mount removal,
addition or option change cannot become equivalent through sorting. Input evidence
is not mutated. Only outer mount-list ordering is ignored; potentially meaningful
ordering within an option value is preserved.

The original encrypted checkpoint, VERIFICATION.json and restore-evidence.json
remain untouched. Their original digest binds v1's order-sensitive baseline.
[Derived v2 recovery binding](PHASE3E_RECOVERY_BINDING_V2.json) pins those exact
source bytes/hashes, the original digest and the new canonical digest. It records
the already completed seven-record restore, not a new restore or AWS inspection.
The new runtime candidate requires the canonical digest and the derived evidence
file's SHA-256. The old evidence cannot silently satisfy a changed binding.
This derivation and its hash require explicit review/approval before execution.

## Whole-run deadline

The runner starts one monotonic budget before authorization: **300 seconds total**,
with the final **60 seconds reserved for cleanup**. Work must finish before second
240. Approval scope is now `phase3e-one-shot-v2`; exact run limits must be present
and equal to these constants, so a v1 approval or changed deadline is rejected.

Checks bracket authorization, local and remote preflights, the single capture,
pre-send baseline verification and both delivery verifications. Native subprocess,
AWS CLI, tunnel listener/ownership checks, session creation polling, HTTP requests,
file-hash chunks, retry waits and cleanup waits use shrinking remaining budgets.
The native sampler validates a finite positive capture budget no greater than
45 seconds, checks its Stopwatch before query creation and every `ReadEvent`,
shrinks each read wait, and checks expiration before extracting returned metadata.
The parent subprocess timeout remains authoritative across PowerShell startup.
The existing 60-second delivery deadline and ten-second request limit also apply;
the earliest deadline wins. Remote commands receive a bounded execution timeout;
cleanup cancels only an owned outstanding command. Remote process polling itself
cannot start another AWS call after its work budget expires.

At work expiration, stop with `run_deadline`; no new capture, native resume,
replacement state or Windows read is initiated. An interrupted capture keeps its
durable capture-started latch and does not become resumable. Already staged bodies,
source IDs, receipts, checkpoints/bookmarks and the POST ledger remain unchanged
for separately approved reconciliation. SQLite lock waits are limited to one
second and long SQL execution has a progress handler. Atomic SQLite commits remain
atomic; no background thread mutates the outbox or interrupts a commit.

Cleanup receives only the remaining absolute budget; it does not reset a timer.
Cleanup network/process waits are additionally capped at ten seconds each so an
AWS cancellation cannot monopolize the entire reserve. Owned session/command/
port/process identifiers are durably recorded before teardown begins and cleared
only after confirmed cleanup; deadline exhaustion retains that recovery record.
Owned session/process teardown, port checks, state reporting and handle closure
share it. Expiration cannot report success or `cleanup_ok=true`. Pending identifiers
are retained where the filesystem remains available. Resources are closed without
deleting the outbox, state or database rows. A cleanup failure or hard OS/process
kill may leave a session requiring operator reconciliation. These application and
subprocess deadlines are not a guarantee against an unresponsive operating system,
blocked filesystem/kernel operation or machine suspension; an external supervisor
must preserve the same no-recapture rule if operational hard termination is needed.

## Activation mechanism review — design only, none enabled

All declarations remain disabled:

- `windows_events.REAL_COLLECTION_APPROVED = False`
- `ssm_transport.AWS_TRANSMISSION_APPROVED = False`
- `$Phase3BRealCollectionApproved = $false`

The [final audit](PHASE3E_RC_V2_FINAL_AUDIT.md) and [activation design](PHASE3E_ACTIVATION_DESIGN.md) add a test-only lifecycle model and an explicitly non-runnable template. There is still **no approved runnable production activation mechanism**. Python's two gates
are runtime module booleans; the PowerShell entry point independently initializes
its gate to false on every invocation. Python flag changes alone cannot authorize
that entry point. CLI parameters, approval JSON, an environment variable or a new
generation do not override any gate. This candidate adds no bypass, enabled copy,
activation script, scheduler or automatic teardown that pretends to authorize a run.

A future activation proposal must be separately implemented/reviewed and approved
with its exact launcher/native entry-point bytes and resulting hashes. It must
authorize only one reviewed process/capture, preserve committed disabled defaults,
handle expiration and failure without another query, drop authorization after
owned-resource cleanup, and reject reuse. Do not patch committed gates, rely on
PowerShell execution-policy changes or make an enabled reusable checkout.

## Validation and remaining prerequisites

Synthetic regressions cover reordered mounts across baseline/delivery verification;
every mount field/option change, addition/removal and malformed/duplicate mounts;
whole-run expiry in preflight, capture, staged outbox, delivery, verification and
cleanup; latch/no-recapture behavior; retained durable state; shrinking native/AWS
and cleanup timeouts; and rejection of v1 approval/deadline overrides.

Complete suite counts are recorded in the updated manifest. PowerShell suites run
in fresh no-profile processes with fabricated records/bookmarks/ACLs only. When
Windows blocked direct `-File` execution from the UNC path, the same reviewed test
files were read into script blocks; execution policy/settings were not changed.

Remaining approvals: v2 code hashes and derived recovery binding; reviewed one-shot
activation mechanism; separate protected Windows state-parent provisioning; exact
fresh child path/alias/generation; quiet window and current destination/database/
recovery preflights; ten-event/eight-field egress, budgets and retention contract;
and the complete final runtime approval-file hash plus explicit instruction to
execute once. The protected candidate keeps quiet-window confirmation false.

Native WES/ACL/SSM runtime behavior remains unproven by fabricated tests. The
encrypted backup and key share a workstation failure domain. Current AWS health,
baseline and exact audit/metrics retention durations were not rechecked. Partial
delivery and hard-kill recovery require operator reconciliation; no automatic
recapture/drain, row deletion or production restore is authorized.

The final audit additionally corrects type-sensitive mount comparison, work-phase SQL deadline checks and teardown after evidence-write failure; see its regression results.
