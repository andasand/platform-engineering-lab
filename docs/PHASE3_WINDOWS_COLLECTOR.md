# Phase 3B: Windows 11 security collector — synthetic validation complete

The idempotent Security Log Ingestor is deployed at revision
`be5fd6dec0cb85f9f3199944a45f0390b12b982c`. Phase 3B's collector changes are local;
the ingestor, database schema, AWS checkout, and application containers were not
modified by this phase. A real SSM tunnel carried **only synthetic events**.
**Actual Windows Security logs have not been read or transmitted.**

Phase 3C is prepared as a separate [local-only approval plan](PHASE3C_LOCAL_VALIDATION_PLAN.md):
at most five recent records per ID (15 total), metadata property selection instead
of full XML, aggregate-only reporting, no elevation and no AWS transmission.
It has not been approved or executed; the Phase 3B real-read/delivery gates remain off.

## Existing API and database contract

Reviewed the deployed revision and [`SecurityEvent` / `POST /events`](../services/log-ingestor/main.py).
The API accepts one object per POST, normalizes severity, validates IP addresses,
and stores the validated payload in PostgreSQL `security_events` and `raw_event`.

| Field | Phase 3B mapping |
| --- | --- |
| source_event_id | `winsec:v1:` + SHA-256 of assigned alias, log generation, channel and EventRecordID |
| timestamp | TimeCreated in UTC; seven-digit Windows fractions normalized to microseconds |
| service | windows-security-collector |
| event_type | windows.logon_success, windows.logon_failure, windows.process_created |
| severity | INFO for 4624/4688, WARNING for 4625 |
| source_ip / username | null; never copied from the log |
| message | Generated event-ID/source-key summary; synthetic mode explicitly says Synthetic |

`/ready` must advertise `capabilities.source_event_id = "v1"` before draining.
Identical source ID/content returns the original database ID. Changed content
returns 409; invalid input returns 422. The nullable unique column from migration
002 already exists; no API change, migration, new AWS resource, or restart is
needed. There is no application authentication or bulk endpoint. SSM authenticates
the session opener, not each local HTTP caller; use a trusted workstation/account.

## Implemented source adapter and privacy policy

[`windows_events.py`](../collectors/windows_security/windows_events.py) accepts
allowlisted metadata from the native bridge. Full Event XML parsing is confined to
fabricated fixtures. The native bridge
[`read_security_events.ps1`](../collectors/windows_security/read_security_events.ps1)
uses .NET EventLogQuery/EventLogReader on the local Security channel. It filters
Microsoft-Windows-Security-Auditing provider IDs 4624, 4625 and 4688, reads forward
in bounded batches, and resumes using a native EventBookmark with an offset of 1.
Microsoft documents the [bookmark seek semantics](https://learn.microsoft.com/en-us/dotnet/api/system.diagnostics.eventing.reader.eventlogreader.seek?view=netframework-4.8.1).
Phase 3D's [`security_metadata.ps1`](../collectors/windows_security/security_metadata.ps1)
selects only provider, channel, event ID, record ID, timestamp, and LogonType for
4624/4625. It never requests EventData for 4688, full Event XML or rendered messages.

| ID | Filter after metadata selection | Redacted result |
| --- | --- | --- |
| 4624 successful logon | Logon types 2, 7, 10 and 11 only | Event type and timestamp; no username/IP |
| 4625 failed logon | All logon types | Event type and timestamp; no username/IP |
| 4688 process creation | All selected records | Event type and timestamp; no executable path or command line |

Other providers/channels/IDs and successful network logons are discarded. In
particular 1102 is outside the new Phase 3B policy. The original offline Phase 3
CLI and `synthetic-security-v2` policy remain backward compatible in their own
state directories; do not reuse that state as a Phase 3B policy.

Allowlisted reconstruction drops raw XML, Computer/hostnames, SIDs, domains,
usernames, source IPs, paths, executable names, command lines, rendered messages,
and arbitrary EventData before SQLite persistence or network transmission.
4688 can contain plaintext command-line arguments when enabled by audit policy;
those fields are deliberately not retained ([Microsoft guidance](https://learn.microsoft.com/en-us/windows-server/identity/ad-ds/manage/component-updates/command-line-process-auditing)).
No full Event XML enters the native pipe. Only the needed LogonType EventData
field is selected. DTD/entity declarations in bookmark/fixture XML,
malformed metadata and oversized inputs are rejected. Console output contains counts,
receipts, statuses and sanitized errors, not payloads or raw native process errors.
The versioned metadata anchor hash is stored locally for log-gap detection.
It hashes only the selected values, including all seven timestamp fractional
digits. It cannot detect changes confined to excluded fields. Timestamps/types
still reveal activity. See [Phase 3D](PHASE3D_METADATA_INTEGRATION.md).

## Durable staging, checkpoints and retry

The existing SQLite outbox remains the delivery queue. Its new additive
`source_cursors` table holds stream, last record ID, native bookmark and anchor
hash. Queue insertion, numeric capture checkpoint and native cursor update share
one transaction. Filtered entries advance the capture checkpoint; rejected batches
or full queues do not. An older/replayed batch cannot move a cursor backwards.

On native resume, the bridge first locates the bookmarked record and compares its
versioned metadata anchor hash. Missing/changed anchors, stale bookmarks, retention gaps or ID
reuse stop collection. It never silently resets a checkpoint or log generation.
A distinct assigned alias and explicit log generation are required; a reboot is
not a new generation. Resume without a bookmark fails until the user approves an
explicit initial position. `--start oldest` is a bounded-batch historical read,
not a default or permission to backfill automatically.

Each native batch is at most 100 events. Delivery uses the existing count/byte
bounds, sequential POSTs, five-attempt persistent budget, exponential jittered
backoff, receiver capability check, and ACK/source-ID matching. A crash/lost ACK
leaves a retryable durable record; replay preserves the exact payload and source
ID. 409/422 block and retain events. Retry exhaustion never deletes data. Identity
sequence gaps from duplicate attempts are normal. A single-process lock protects
each state directory; remove a stale lock only after verifying its owner is gone.

Phase 3D policies are separate: `windows-security-3d-synthetic-metadata-v1` and the locked
`windows-security-3d-real-metadata-v1`. They cannot share queued events. Old Phase 3B
state requires explicit migration review because its anchors hashed full XML. Policy mismatches
fail; there is no automatic conversion/relabeling of old or synthetic outboxes.
ACKs are also bound to the delivery destination: an offline simulator outbox
cannot be reused for AWS, and unbound historical state requires reconciliation
before adoption. The real-tunnel test artifact predates this additional binding
and is evidence, not a state directory to repurpose automatically.
On Windows restrict the state directory's NTFS ACL to the collector identity and
administrators before real use; Python POSIX mode 0700 is not an NTFS ACL setup.
The current WSL2 test state is mode 0700. Production account/ACL, auditing policy,
initial position, retention/backpressure and recovery behavior still need review.
No audit settings, permissions, scheduled tasks or Windows services were changed.

## Real-collection approval gates — still OFF

`REAL_COLLECTION_APPROVED = False` in Python rejects the Windows source before
creating a process, touching a log or opening an AWS session. The PowerShell file
independently has `$Phase3BRealCollectionApproved = $false` before any EventLog API.
These are not command-line switches. The SSM sender also refuses real-event mode
unless the Python approval gate is enabled and the matching real policy is used.
Phase 3D release preparation separately sets `AWS_TRANSMISSION_APPROVED = False`
in `ssm_transport.py`; this blocks all synthetic/real SSM sessions and sends before
AWS CLI, credential, socket or HTTP access. Historical SSM commands below are
evidence and require new explicit approval before that gate may change.
After any future source approval, the native reader additionally requires enabled
Event Log Readers and rejects an elevated administrator token. No permissions or
settings are changed by that check.

Neither gate was enabled for this task. Only a future explicit user approval may
permit changing them, choosing a separate real state directory, and exercising
native reads. `--source windows` currently fails immediately. No real event is
marked synthetic to bypass the gate. A fixture's `synthetic=true` is a test
convention, not proof about arbitrary user-supplied data; use fabricated fixtures.

The native adapter is implemented and PowerShell syntax-checked on Windows 11,
but actual EventLog API reads, permissions and live bookmark recovery are **not
runtime-validated**, because doing so would violate the current collection boundary.
The local native-bridge orchestration test uses fabricated process output only.

## Managed SSM transport

[`ssm_transport.py`](../collectors/windows_security/ssm_transport.py) owns the CLI
session lifecycle; [`phase3b.py`](../collectors/windows_security/phase3b.py) stages
and drains through that transport. Account/profile/region/target are fixed to the
existing lab: account `598387452073`, profile `platform-lab`, `us-east-2`, instance
`i-0ae38585502b57a05`, remote **8002**. STS identity is checked before forwarding.
Only `AWS-StartPortForwardingSession` is used; there is no arbitrary remote host,
public URL, SSH, new security-group rule, application AWS credential or fallback.

```mermaid
flowchart LR
  XML[Synthetic fixture / future approved EventLogReader] --> Filter[Filter and redact]
  Filter --> Queue[SQLite outbox + native bookmark transaction]
  Queue --> Local[Owned loopback listener]
  Local -->|encrypted SSM session| EC2[EC2 127.0.0.1:8002]
  EC2 --> API[Existing FastAPI events]
  API --> PG[Existing PostgreSQL unique source_event_id]
```

The transport rejects occupied local ports, verifies an exclusively loopback
listener owned by the managed CLI/plugin process tree, checks session/listener
liveness before readiness and every POST, and disables HTTP proxies and redirects.
Linux/WSL2 uses `ss`/process groups; Windows uses Get-NetTCPConnection and process
parentage. A tunnel exit stops delivery; it never attaches to an unrelated listener
or sends directly to EC2. Context cleanup terminates only the session it created
and closes the local process tree. [AWS's forwarding documentation](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-sessions-start.html)
describes the private-session transport. No transcript or credential-bearing CLI
output is written to logs. Use short-lived profile credentials kept outside code.

## Commands and local tests

Runtime: Python 3.10+, standard library. Native Windows source additionally uses
Windows PowerShell/.NET; managed forwarding needs AWS CLI, Session Manager plugin,
and the approved existing operator permissions. Install/configure neither IAM nor
auditing automatically. Default command is synthetic and offline:

```bash
python3 -m collectors.windows_security.phase3b
python3 -m collectors.windows_security.phase3b
# First run: 3 selected/ACKed; second: zero new staged or delivered records.
```

The explicitly approved synthetic tunnel command (retains three synthetic rows
on first delivery of this fixture identity; repeat/restart is idempotent):

```bash
python3 -m collectors.windows_security.phase3b --transport ssm \
  --state-dir .collector-state/phase3b-ssm --local-port 18002
```

On Windows substitute `py -3` for `python3`. Use a distinct assigned identity and
generation for future real sources; do not copy the synthetic fixture identities
onto real machines. The CLI runs one capture batch and drains pending deliveries
with a deadline, then closes its tunnel. It does not install an unattended agent.

Full local suite and read-only configuration validation:

```bash
bash scripts/test-phase3-local.sh
python3 infra/deploy/check-config.py
```

Tests cover XML allowlists/redaction, 4624/4625/4688 API compatibility, native
bookmark/outbox atomicity and monotonic progress, restart/lost-ACK replay, source
mode isolation, XML/entity limits, real-read/transmission guards, wrong-account and
non-owned/non-loopback tunnel rejection, and existing ingestion/rollout regressions.
Final local validation passed **58 tests** (16 existing collector, 13 API/database,
13 rollout-verifier, 16 Windows adapter/transport). Both native bridge and Windows
listener-verifier PowerShell syntax checks passed without executing their APIs.
The final managed CLI repeated the synthetic SSM delivery using destination-bound
state, retained receipts 10/12/13, then staged/delivered zero on a second run.
The full suite uses a new disposable local PostgreSQL container; existing containers
are not restarted. The PowerShell parser test does not execute the bridge.

## Recorded real-tunnel synthetic trial — 2026-10-30

The trial ran from WSL2 through an actual managed SSM forwarding session after
local tests. It fed only the checked-in fabricated Event XML through the adapter.

| Check | Result |
| --- | --- |
| 4624 / 4625 / 4688 | Stored as IDs **10 / 12 / 13** |
| Simulated lost ACK after real delivery | Restarted outbox, retried, returned original ID 10 |
| Replay all three | Same IDs, no duplicate records |
| Changed content / invalid severity | HTTP **409 / 422** |
| Numeric/native cursor | Persisted record 6, including filtered entries |
| Database | **4 → 7 rows**, exactly three new synthetic records; prior four fingerprints unchanged |
| Deployed source | Remains **be5fd6dec0cb85f9f3199944a45f0390b12b982c** |
| Services | All five healthy; IDs/images/start times/restarts/mounts unchanged |
| Prometheus | EventFlow and log-ingestor both UP with fresh scrapes |
| Cleanup | Managed SSM session terminated; local listener closed |
| Actual Windows logs | **None read or transmitted** |

Evidence is `/tmp/phase3b-ssm-validation-20261030T171233Z/RESULT.json` on WSL2;
its redacted outbox/receipts are under that directory's `state/`. Temporary `/tmp`
evidence may disappear; preserve it in approved protected storage if needed.
The existing encrypted four-record backup remains a pre-trial recovery point and
does not include these three new synthetic rows. Do not rerun the historical
four-record deployment gates against the later seven-record state.

No collector source was pushed/deployed to AWS, no backend image was rebuilt,
and no application/service restart, Terraform, IAM, security-group or public-port
change occurred. The real native adapter and Windows-specific listener ownership
branch still need runtime validation after the appropriate explicit approval.
