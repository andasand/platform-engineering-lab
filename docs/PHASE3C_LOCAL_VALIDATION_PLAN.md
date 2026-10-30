# Phase 3C: approval required for a bounded local Windows log test

Status: **prepared, not approved, not executed**. The Phase 3B implementation passed
all **58 local tests** and configuration/syntax checks; the local commit containing
this plan records that validated source. No real Windows Event Log query, permission
probe, audit-policy change, elevation request, AWS session, push or deployment is
part of this preparation. Both existing real-collection approval gates stay false.

## Exact proposed sample

One manual run on this Windows 11 workstation, under the current **non-elevated**
Windows identity. Query only the local **Security** channel and provider
**Microsoft-Windows-Security-Auditing**, separately for these IDs:

| ID | Eligible events | Maximum returned event records |
| --- | --- | ---: |
| 4624 | Successful logons with LogonType 2, 7, 10 or 11 | 5 |
| 4625 | Failed logons, any LogonType | 5 |
| 4688 | Process creation | 5 |
| **Total** | **Most recent eligible events from the last 24 hours** | **15** |

Use reverse chronological EventLogReader queries. Apply the provider, ID,
24-hour window and 4624 logon-type filters in the query. Stop each query after
five returned records or end-of-results. The log engine may search more entries
to evaluate the filters; the test materializes at most 15 event records. There
are no bookmark-anchor probe reads outside this cap, no fallback to older history,
no repeated polling, subscription, scheduled task or continuous collector.
The time filter must require event age from zero through 86,400,000 milliseconds;
future timestamps are excluded rather than treated as part of the last 24 hours.

If an ID has fewer than five qualifying entries, sample fewer and report the
count. Zero matching entries is a valid result; do not generate test logins or
processes to populate the log and do not change auditing to obtain missing IDs.

## Exact field-access and retention contract

These are the **only event properties** the proposed test will request. They
are examined in local process memory and are not written to a raw-event file,
outbox, database, transcript or network request.

| Field / selector | Purpose | Retained after the test? |
| --- | --- | --- |
| System/Provider/@Name | Confirm the allowed provider | No; only validation success/failure |
| System/Channel | Confirm Security channel | No; only validation success/failure |
| System/EventID | Per-ID sampling and mapped type validation | Only aggregate counts for 4624/4625/4688 |
| System/EventRecordID | Positive identity, distinctness and bookmark consistency | No record IDs in the report |
| System/TimeCreated/@SystemTime | Validate timezone, precision and the 24-hour window | No individual event timestamps in the report |
| EventData/Data[@Name='LogonType'] | Filter 4624; inspect type for 4625 if present | No per-event logon types in the report |
| EventRecord.Bookmark.BookmarkXml | In-memory channel/record-ID consistency check | No bookmark or checkpoint saved |

For 4688, no EventData properties are requested. Bookmark XML contains channel
and record-position metadata, not the full Event XML. All event objects and
selected values are disposed/released at the end of the one-shot run.

The report will contain only fixed policy parameters, sample counts per ID,
validation pass/fail counts, and a sanitized success/access-denied/error status.
No new idempotency key, API event payload or persistent collector cursor will be
created. This test does not mark sampled events as ingested or acknowledged.

### Excluded fields — never requested or rendered

- Full Event XML, rendered Message/FormatDescription, and raw event payloads.
- Computer name, account names, domains, SIDs, user identity and Security/@UserID.
- Source/destination IPs, ports, workstation names and network addresses.
- CommandLine, NewProcessName, ParentProcessName, executable/file/registry paths,
  process IDs, logon IDs, credentials, tokens and arbitrary EventData/UserData.
- Other System metadata: Execution/process/thread fields, Correlation, Task,
  Opcode, Keywords, Version and Level. Severity/type checks use the fixed
  collector mapping, not additional properties from the event.

Unlike the existing Phase 3B native bridge, the Phase 3C test must **not call
ToXml()** and then discard sensitive fields. It will use .NET
EventLogPropertySelector/GetPropertyValues for just the selectors above and the
separate bookmark property. Microsoft's
[property selector](https://learn.microsoft.com/en-us/dotnet/api/system.diagnostics.eventing.reader.eventlogpropertyselector)
and [GetPropertyValues](https://learn.microsoft.com/en-us/dotnet/api/system.diagnostics.eventing.reader.eventlogrecord.getpropertyvalues)
documentation describe this interface. The 24-hour query pattern is documented
in [Consuming Events](https://learn.microsoft.com/en-us/windows/win32/wes/consuming-events).

## Execution boundaries after approval

1. Approval must explicitly cover this local-only, maximum-15-record field scope.
   Do not interpret it as approval for the full-XML Phase 3B reader or AWS delivery.
2. Prepare/review a dedicated one-shot local test using the selectors and limits
   above. It must contain no AWS/SSM/HTTP client, collector drain or real outbox
   call. Do not enable either global Phase 3B approval flag to run this test:
   those flags also participate in the future real-delivery path.
3. Run with the existing non-elevated Windows token and no PowerShell profile or
   transcript. No RunAs/UAC, group-membership/ACL changes, privilege grants,
   `auditpol`, `wevtutil` configuration, channel clearing or policy commands.
4. If permission is denied, stop and report **access denied**. Do not retry as
   administrator or request elevation automatically; that needs separate approval.
   Stop on malformed metadata, unexpected provider/channel, or any over-limit read.
5. Release the reader/selector/event handles, discard all per-event values and
   report aggregate results only. Keep AWS transmission and ongoing collection off.

This validates native field access and bounded sampling only. It does not runtime
validate full-XML acquisition, a persistent bookmark resume, raw-XML anchor hashing,
continuous collection, Windows SSM listener ownership, or real-event ingestion.
Those remain separate scopes. Do not silently broaden this approval to cover them.

## Current preparation evidence

Phase 3B's existing tests use fabricated XML, mocked native process output and a
disposable local PostgreSQL instance. The previously authorized Phase 3B SSM trial
used only synthetic events and is historical evidence; it will not be repeated
for this preparation. Current deployed revision remains recorded as `be5fd6d`,
with seven records after that synthetic trial; no live AWS check is performed here.

Before any actual EventLogReader call, stop and present the field list, 5-per-ID /
15-total cap, retention contract and no-elevation/no-network scope for approval.
