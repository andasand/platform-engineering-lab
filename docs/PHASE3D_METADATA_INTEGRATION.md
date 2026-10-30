# Phase 3D metadata-only collector integration

Implementation and fabricated-data tests only. Real Windows collection and
real-event AWS delivery remain disabled. No push or deployment is authorized by
this change.

## Reader and data contract

`collectors/windows_security/read_security_events.ps1` retains its independent
`$Phase3BRealCollectionApproved = $false` gate. The Python source gate remains
`REAL_COLLECTION_APPROVED = False`, before any process or native API call. The
existing real-event SSM delivery path depends on that gate too. Release preparation
also adds `AWS_TRANSMISSION_APPROVED = False`: all SSM session/CLI and sender
entry points reject both synthetic and real transmission before credentials,
socket creation or HTTP. No AWS operation was performed during integration or testing.

The native entry point calls the definitions-only `security_metadata.ps1` helper.
It incorporates the validated Phase 3C v3 techniques:

- `GetPropertyValues` selectors request provider, Security channel, event ID,
  positive record ID and timestamp. Only 4624/4625 request LogonType; 4688 never
  requests EventData. No full Event XML, messages, identities, IPs, paths or
  command lines are acquired.
- Local FILETIME `DateTime` values are converted with `ToUniversalTime`, retaining
  all seven fractional digits. Unspecified time zones fail closed.
- Framework `EventBookmark` text is obtained through the public `ISerializable`
  interface's `BookmarkText` entry. Resume restores an object through its
  protected serialization constructor. No private fields or binary formatter
  are used. Bookmark XML is size bounded, has DTD/external resolution disabled,
  and must identify the matching Security record.
- The process must have enabled Event Log Readers and must not be elevated.
  Checks do not alter the token, permissions or Windows settings.

The local pipe contains a bounded list of `{metadata, bookmark}` objects.
Python rejects extra fields, malformed timestamps, mismatched bookmarks, invalid
native source metadata and responses exceeding the requested batch size before
staging anything. Full-XML native staging is rejected even if a future metadata
source approval is granted. The XML fixture adapter remains synthetic-only and
converts fabricated fixture XML to the same metadata staging path.

## Collector semantics preserved

Phase 3C's 15-event / 24-hour reverse-order sampling limits belong to the one-shot
validation probe. They are not applied to the durable collector: Phase 3D retains
Phase 3B's ascending batches of 1–100 records, explicit `oldest`/`resume` start
policy and bookmark seek offset 1. Applying the probe's rolling time window or
descending order would skip a backlog or violate the ordered capture checkpoint.
No real capture was run under this integration approval.

Provider/ID query filters remain 4624, 4625, 4688 from
Microsoft-Windows-Security-Auditing. Downstream filtering retains only logon types
2, 7, 10, 11 for 4624 and all types for 4625/4688. A filtered successful network
logon still advances the capture checkpoint without creating a delivery payload.

Payload mapping, redaction, six-digit UTC API timestamps, `winsec:v1:` source IDs,
durable retry budgets/backoff, ACK checks and destination binding are unchanged.
Queue insertion, checkpoint and bookmark remain one SQLite transaction. Replays
do not move the cursor backwards or create new delivery identities. Rejected or
over-capacity batches do not partially advance state.

## Metadata resume anchors and state compatibility

Resume still probes the single anchored record before seeking, with no silent
fallback for missing/changed anchors or stale bookmarks. The probe uses the same
selectors and never full XML. It is separate from the bounded capture batch,
as in Phase 3B; this is not the Phase 3C one-shot sampler.

The anchor is SHA-256 of ASCII values joined by LF, with no final LF:

1. `winsec-metadata-v1`
2. channel
3. provider
4. event ID (decimal)
5. record ID (decimal)
6. UTC timestamp with exactly seven fractional digits and `Z`
7. LogonType (decimal) or `-` when absent

Python and PowerShell share a tested fixed vector. Bookmark formatting is not
hashed. The digest detects identity/selected-metadata changes and missing anchors;
it cannot detect changes only in excluded fields or an exact reuse of all selected
metadata. Full-XML equivalence is deliberately no longer claimed.

Policy identifiers are now `windows-security-3d-synthetic-metadata-v1` and
`windows-security-3d-real-metadata-v1`. Old Phase 3B anchor state is rejected for
explicit migration review. No existing queue, receipt, cursor or bookmark was
deleted, relabeled or migrated. Source event IDs retain their original algorithm.
Do not replace an old queue with a fresh directory to bypass pending delivery or
reuse an offline queue as AWS state; migration/reconciliation is separate work.

Release preflight checks an existing database's policy through a read-only
connection before writable initialization, schema creation or recovery of
interrupted deliveries. Legacy or unversioned history is rejected unchanged.
Resume also requires the native cursor and numeric checkpoint to agree; missing
or inconsistent pairs fail before launching PowerShell, even with `start=oldest`.

### Release state inventory and remaining migration risk

The release audit searched this checkout (including ignored collector paths),
accessible WSL home and temporary directories, and the Windows user's local
temporary, Desktop, Documents and Downloads locations for collector outbox and
receiver databases. No existing collector database was found. The documented
historical `/tmp/phase3b-ssm-validation-20261030T171233Z` artifact is absent in this
environment. No existing state was opened through the collector or modified.
Unrelated protected temporary directories could not be searched. External/custom
state directories and archived artifacts are not covered by this inventory.

No discovered state needs migration for a fresh offline release. Any retained
Phase 3B state found elsewhere still needs explicit migration/reconciliation:
the old SHA-256 digest cannot be converted into a metadata digest without the
original selected values or a separately authorized anchor read. Merely relabeling
the policy, replacing the hash, resetting the generation, or bypassing pending
deliveries with fresh state is unsafe. Preserve queued payloads, source IDs,
ACK receipts, destination binding, checkpoint and bookmark during any future
migration. This release provides rejection, not an automatic migration tool.

## Verification

Run the full Python/PostgreSQL suite with:

```bash
bash scripts/test-phase3-local.sh
```

It creates only a disposable PostgreSQL test container on a non-default loopback
port, uses fabricated fixtures and removes its own container afterward. It does
not load `.env`, use the normal Compose project or access deployed services.

`scripts/test-phase3d-synthetic.ps1 -Root <checkout>` performs syntax checks and
native-helper tests in Windows PowerShell. It loads definitions only and replaces
all native reader/selector/token boundaries with in-memory fakes before capture
tests. It uses actual .NET Framework bookmark objects containing fabricated text.
Coverage includes UTC/local/FILETIME precision, serialization and restore, cursor
seek, anchor changes/missing anchors, malformed bookmarks, ordering, limits,
disposal, token rejection and no fallback. The approved Phase 3C candidate scripts
remain unchanged. The old v1 synthetic reproduction now takes `-OriginalPath`
instead of embedding a workstation-specific path.

The Python regressions cover metadata contract rejection, filtering/redaction,
atomicity, policy compatibility, restart/replay and lost ACKs. A metadata-to-outbox
integration test delivers fabricated events to the actual API and disposable
PostgreSQL instance, then verifies unchanged IDs, receipts and cursors on restart.

Final release results: **76 Python tests passed** (16 collector tests plus 60
adapter/API/rollout/release tests, with no skips); **862 PowerShell synthetic
assertions passed** (97 Phase 3C v2, 122 Phase 3C v3, 643 Phase 3D). Fresh-state
initialization, byte-preserving legacy rejection, unversioned-history rejection,
inflight-delivery recovery, inconsistent checkpoints and all disabled gates are
covered by release regressions. PowerShell parsing, Python compilation, shell syntax and `git diff
--check` passed. The suite emitted an existing Starlette/httpx deprecation warning;
it did not affect the results.

No Windows Security events, permissions, Terraform, IAM, security groups or
deployed services were accessed or changed. Continuous collection was not enabled.
