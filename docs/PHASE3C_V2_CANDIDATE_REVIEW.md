# Phase 3C v2 candidate: synthetic diagnosis only

Status: prepared for review; **no additional Windows Security events read**.
The original script and the existing Phase 3C plan are unchanged. This candidate
has not been approved or executed against live events.

## Evidence and limits

The authorized v1 run returned one 4624 record and stopped with
`validation_failed=1`, `validation_passed=0`, `status=stopped_error`.
That means its explicit combined `$ok` check failed. A conversion exception alone
would not have incremented that failure counter. Its report cannot identify the
failed conjunct retrospectively; the sampled metadata was not retained.

The possible false conditions were:

- Provider or channel mismatch, unexpected event ID, or nonpositive record ID.
- Duplicate record ID. This is unlikely for the first record with an empty set.
- Negative event age or age greater than 24 hours.
- 4624 logon type outside 2, 7, 10, 11.
- Bookmark channel or record ID inconsistent with selected metadata.

The provider, event ID, age and logon type also have query filters. They still
need validation, but correct query filtering makes mismatches less likely.

The reproducible defect is the timestamp conversion:

```powershell
$stamp=[DateTime]$values[4]
$stamp=[DateTime]::SpecifyKind($stamp,[DateTimeKind]::Utc)
```

The .NET Event Log bridge converts native FILETIME values with
`DateTime.FromFileTime`, which produces local time. `SpecifyKind` relabels that
local clock reading without adjusting its ticks. At UTC minus four hours, an
event truly 23 hours old appears 27 hours old and fails the upper age bound.
This is a likely cause, **not a confirmed explanation of the discarded live
record**. A record near the 24-hour boundary could also age out between native
query evaluation and validation; v2 keeps the strict bound and reports the rule.

Primary references:
[Microsoft .NET Framework Event Log bridge](https://github.com/microsoft/referencesource/blob/main/System.Core/System/Diagnostics/Eventing/Reader/NativeWrapper.cs),
[DateTime.FromFileTime implementation](https://github.com/dotnet/runtime/blob/main/src/libraries/System.Private.CoreLib/src/System/DateTime.cs).

## Proposed correction and diagnostics

Candidate: `scripts/phase3c/phase3c-once-v2.ps1`

SHA-256:
`474bc450e4c1c6c36cf77e93f6e9ee99863b45b5903a8e4785d3c1b6fcde8386`

The validator accepts UTC or local `DateTime` values, converts with
`ToUniversalTime()`, preserves tick precision, and rejects unspecified time zones
and malformed timestamps. It keeps the inclusive zero-through-24-hour range.

Validation failures now return the first failed rule as a fixed identifier and
aggregate count in `failure_rules`. Rules cover metadata shape, provider,
channel, event ID, positive/distinct record ID, timestamp type/kind/lower/upper
bounds, eligible 4624 logon type, and bookmark structure/channel/record ID.
No metadata values, timestamps, record IDs, bookmark text, input-derived strings
or exception messages are rendered. Operational errors report only a fixed
`error_stage` and sanitized status, including `access_denied`.

Default invocation defines functions only. A future live invocation would require
explicit `-Mode Collect`, a newly approved checksum and a separate authorization.
The collection function also refuses an elevated token or one without enabled
Event Log Readers. Queries, selectors, reverse ordering and five-per-ID limits
retain the plan's scope. No event is reread to diagnose an error. Readers,
selectors and returned records are disposed; metadata is not persisted. The
existing Phase 3B gates remain unchanged.

## Synthetic verification

- The exact extracted v1 validation expressions passed fabricated recent UTC and
  local metadata, and failed fabricated local metadata 23 hours old in the
  workstation's current timezone. No reader was constructed for this reproduction.
- V2 passed **97 assertions**, including each rule, UTC/local and native FILETIME
  timestamps, single-tick age boundaries, all four eligible logon types, optional
  missing 4625 logon type, and 4688 with no EventData selectors.
- In-memory fake readers verified 15 total / five per ID with no sixth probe,
  valid empty results, immediate stopping on failure, no retry on access denied,
  token refusal before reader creation, handle disposal and suppression of
  fabricated sensitive canaries in metadata and exception messages.
- PowerShell candidate syntax: **zero parse errors**.

Artifacts: `scripts/phase3c/reproduce-v1-synthetic.ps1` and
`scripts/phase3c/test-v2-synthetic.ps1`. The latter loads definitions only and
replaces all native boundaries before testing orchestration.

Windows blocked direct script execution from the WSL UNC path. Tests were run
as inline PowerShell commands loaded from these local files; no execution policy
or other Windows settings were changed. No live candidate run, permission
changes, AWS calls, or continuous collection occurred. Approval is requested only
as a subsequent user decision; this diagnostic task stops here.
