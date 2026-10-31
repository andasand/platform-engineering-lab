# Phase 3E one-shot runner — implementation review

> Historical v1 description/results. The local [release candidate v2 review](PHASE3E_RC_V2_REVIEW.md)
> supersedes code hashes, approval scope, mount comparisons and whole-run deadline.
> No live approval is granted by either version.

Status: **implemented and tested with fabricated data only; no live approval**.
No Windows Security events or AWS services were accessed. No push, deployment,
Windows permission/settings change, legacy migration or service change occurred.

## Entry point and gates

The new entry point is `python -m collectors.windows_security.phase3e`. It has no
synthetic-to-real switch, gate override, capture limit option, recovery/resume
mode or continuous loop over the Windows source. It requires an approval JSON and
its separately reviewed SHA-256, an exact new state directory, host alias and
trial generation. CLI arguments alone cannot authorize a live run.

All existing gates remain false:

- `windows_events.REAL_COLLECTION_APPROVED`
- `ssm_transport.AWS_TRANSMISSION_APPROVED`
- `$Phase3BRealCollectionApproved` in `read_security_events.ps1`

The runner never assigns these flags, patches a source file or calls around the
PowerShell entry-point gate. Python authorization fails before file/state or
process access by default. The native preflight and capture both use the same
independently gated PowerShell entry point. Its existing Phase 3D path is preserved.
Any future activation needs explicit approval of the gate-enablement mechanism
and the resulting code hashes; this implementation does not provide that mechanism.

## Implemented boundaries

[`phase3e.py`](../collectors/windows_security/phase3e.py) orchestrates a single
trial. [`phase3e_live.py`](../collectors/windows_security/phase3e_live.py) implements
the gated Windows/SSM adapters and recovery evidence checks.

1. Reject any existing state directory, including an empty directory, symlink or
   legacy state, before opening it. The Windows parent must already exist at
   `%LOCALAPPDATA%\PlatformEngineeringLab\phase3e`; no ACL changes or parent
   provisioning are performed. Check token, approved path/identity, owners,
   inherited allow entries and reparse points before and after exclusive creation.
   Unrestricted/null/unsafe DACLs fail closed. Add a retained exclusive lock and
   a new real-policy outbox; never delete or adopt existing state.
2. Validate the pinned approval/code manifest and exact account/region/instance/
   profile/port. Verify STS account and SSM online status; open only the existing
   managed private tunnel and check listener ownership/liveness. Check API health
   and source-ID capability, then deployment/API hash, service identities/health,
   fresh scrapes, schema, seven-row baseline and current approved recovery evidence.
   **All of these complete before capture.** Any failure triggers cleanup and
   leaves `capture_started=false`. The live adapter also requires its own completed
   preflight latch; failed rechecks and cleanup revoke that latch.
3. Durably set `capture_started=true` before launching one native capture. The
   new [`phase3e_metadata.ps1`](../collectors/windows_security/phase3e_metadata.ps1)
   uses one query, `BatchSize=1`, ascending order, fixed cutoff minus 24 hours
   through cutoff, provider/IDs and 4624 types 2/7/10/11 filtered in the query.
   It reuses Phase 3D's property selectors, UTC conversion, bookmark serialization
   and validation. No more than ten records total, no eleventh probe or anchor
   read. Revalidate types/window/order before atomic outbox/checkpoint/bookmark
   staging. Mark `capture_complete` only after that commit.
4. Validate the exact eight redacted payload fields, recheck the baseline and
   absence of every proposed source ID, and send only committed outbox bodies
   through `SsmSender(allow_real=True)`. Recheck destination binding per POST.
   Preserve original source IDs, payloads, receipts and existing retry behavior.
5. Permit five attempts per source ID, fifty total POST attempts including the
   duplicate proof, and sixty seconds from first POST with shrinking request
   timeouts. The deadline is checked again after listener verification immediately
   before HTTP. An owned-connection cancellation timer bounds headers/body reads
   even if the response trickles data. Capability requests use the same deadline. Persist a separate
   `post_ledger` entry before each attempt; retries use Unix retry times while
   the deadline uses a monotonic clock. Send one queued item per flush. Refuse
   blocked/unknown results, invalid ACKs, exhausted budgets and deadline expiry.
6. After all ACKs, verify PostgreSQL, then submit one identical saved payload if
   its attempt budget and deadline allow. Never reset ACK state to force replay.
   Require the original receipt and unchanged database row digests. This step
   never invokes the Windows source. Empty samples produce an inconclusive status
   with zero POSTs; unavailable proof budget stops as `duplicate_incomplete`.

Any interruption leaves the directory, capture latch, source IDs, checkpoint,
bookmark, queue and POST ledger intact. Rerunning against that directory is
rejected without changing it. There is deliberately no automatic interrupted-run
recovery command: later recovery requires separate approval and must deliver only
the retained payloads. Do not create a replacement directory to recapture.

## Database and recovery verification

[`phase3e_remote.py`](../collectors/windows_security/phase3e_remote.py) is a fixed
standard-library verifier executed in memory through targeted SSM Run Command;
it is not installed, deployed or imported into an application container. Inputs
are validated source IDs and payload digests, shell-quoted as a JSON argument.
The verifier uses fixed read-only SQL in a repeatable-read UTC transaction with
a statement timeout. It does not run the historical four-row rollout helper.

Existing rows contribute SHA-256 digests of their canonical parsed JSON, including
every column; the schema fingerprint includes columns, constraints and indexes.
The same verifier must produce the approval/recovery baseline. These hashes are
not compatible with the older MD5 formatting fingerprints without fresh approved
read-only verification. Source event IDs and local Phase 3D metadata anchors are
unchanged and are separate from these PostgreSQL evidence fingerprints.

Raw database rows exist only transiently inside the remote verifier. Its stdout
contains counts, IDs/digests, schema flags, service/scrape evidence and verification
flags, never raw row/event values. For trial keys it checks null identity/IP
columns and JSON fields, exact eight-key JSONB payload shape, message/mapping,
event-time equality, canonical payload digest and ACK/database ID. It requires
unchanged baseline rows/schema/services and exactly N additional unique rows.
Sequence gaps are accepted but movement backwards is rejected across checks.

Recovery validation requires a separately approved encrypted archive and restore
evidence JSON. Their on-disk SHA-256 values must match the pinned approval; both
evidence and approval must bind the exact baseline digest, archive hash and prior
isolated-restore verification. The runner does not create/decrypt/restore backups
or turn an operator assertion into proof of a newly tested restore. Missing/stale
evidence is a stop before capture. The supplied template contains placeholders,
false approval flags and no usable recovery point.

## Reporting and cleanup

Console output is a fixed aggregate report: status/reason, per-ID read/staged/
ACKed/verified counts, POST attempt count, capture/duplicate/baseline/cleanup flags.
No exception body, payload, source ID, bookmark, identity or timestamp is rendered.
The protected local SQLite `trial` table retains baseline/cutoff/latch/report
evidence; `post_ledger` retains attempt identity and kind. No transcript/raw native
stdout file is written. The field-egress/storage/Grafana contract is unchanged
from the [execution plan](PHASE3E_CONTROLLED_DELIVERY_PLAN.md).

An unconditional cleanup path cancels only the runner's outstanding command,
terminates its managed tunnel/process tree, checks the saved local port on IPv4
and IPv6 for remaining listeners, closes SQLite/lock handles and retains state.
It checks a port reserved during a failed tunnel open as well. Only connection
refusal establishes a closed port; access errors/timeouts fail cleanup. An absent
IPv6 protocol is the only permitted unsupported-family exception.
Cleanup failure suppresses success. Failed-session/command identifiers are saved
only as protected reconciliation evidence, never in the console summary. A hard
OS/process kill can prevent finally from running; no automatic new capture follows,
and operator session/outbox reconciliation remains necessary.

No rows, state, legacy queues or services are automatically removed or restored.
Already committed rows cannot be undone by stopping the client. Pending/uncertain
deliveries and a failed duplicate proof remain for operator review.

## Approval artifacts and outstanding requirements

- [Code SHA-256 inventory](PHASE3E_CODE_SHA256.json): all eleven execution files.
- [Approval template](PHASE3E_APPROVAL_TEMPLATE.json): intentionally non-runnable;
  fill only from separately approved destination/baseline/recovery evidence.
- Approve the exact driver/helper hashes, complete approval file SHA-256, fresh
  protected path and assigned alias/generation, quiet ingestion window, current
  destination and seven-row baseline, verified recovery artifact, ten-record
  field scope, bounded retry/proof policy and retention/cleanup behavior.
- Separately approve any required existing-gate activation and re-review resulting
  hashes. The approval manifest does not bypass a false gate. No account/session,
  recovery archive or deployed baseline has been checked live during this task.
- Native Windows ACL/ownership, SSM lifecycle and live WES query behavior still
  require the controlled runtime validation; synthetic tests do not establish them.

## Synthetic checks

`bash scripts/test-phase3-local.sh` runs all Python tests against disposable local
SQLite and the guarded loopback PostgreSQL container. Phase 3E tests cover every
preflight failure, existing/legacy state, zero/one/ten/over-limit records, privacy,
lost ACKs, identical duplicate receipts, interrupted capture/delivery, retries,
budgets, deadline expiry, cleanup and unchanged gate defaults. A fabricated-only
end-to-end test uses the actual API/PostgreSQL and production verifier SQL with
all Windows/AWS/service/Prometheus boundaries replaced by fakes.

Run the PowerShell suites independently in fresh no-profile processes:
`scripts/phase3c/test-v2-synthetic.ps1`, `scripts/phase3c/test-v3-synthetic.ps1`,
`scripts/test-phase3d-synthetic.ps1`, and `scripts/test-phase3e-synthetic.ps1`.
They use fabricated metadata/bookmarks, fake native boundaries, query-scope
checks and fabricated ACL security descriptors. No native reader or Windows
Security event is accessed by the test suites.

Final release results: **104 Python tests passed** (16 collector plus 88 discovery
tests, with no skips); **1,020 PowerShell assertions passed** (97 Phase 3C v2,
122 Phase 3C v3, 643 Phase 3D, 158 Phase 3E). Python compilation, shell syntax,
PowerShell parsing and Git whitespace checks passed. The existing Starlette/httpx
deprecation warning remains; it did not affect results. Code inventory hashes
were rechecked against the implementation, and all three safety gates were
confirmed false after testing.

The [release audit](PHASE3E_RELEASE_AUDIT.md) records findings, corrections,
credential/event-artifact scanning and outstanding live-execution prerequisites.
