# Phase 3E one-time activation design — review required

This is a design plus a synthetic reference model, not a production activation
implementation. The collector imports neither the model nor its fake gate bank.
The three production gate declarations remain false. No valid live approval has
been created. The [template](PHASE3E_ACTIVATION_APPROVAL_TEMPLATE.json) is explicitly
unapproved and contains nulls/placeholders. Live execution remains impossible
through the committed entry point until a separately reviewed implementation of
this design and a final exact-hash execution approval are authorized.

## Exact approval contract

The future launcher must receive two independently reviewed SHA-256 values from
the operator: the exact activation-file hash and exact runner-approval-file hash.
It must never derive its trusted expected hash from the supplied file or an
unsigned adjacent sidecar. Hashes bind bytes and do not authenticate a person;
the trusted operator/explicit approval is the authority. Both files live outside
Git in already-provisioned protected local storage. Read regular files through
safe handles, reject reparse/symlink/unsafe ACL paths, reject duplicate JSON keys,
bound input size, and retain the verified bytes to avoid parsing different bytes.

Require all of the following before gate authorization, state creation, AWS
access or Windows Security reads:

- An explicit approval flag and versioned one-shot scope; a unique 256-bit approval
  identifier; UTC not-before/expiry within a ten-minute maximum issuance window;
  at least 300 seconds remaining at admission. No implicit future or expired grant.
- Exact final release commit, manifest SHA-256, all runtime helper/launcher/native
  hashes, exact runner approval SHA-256, and unchanged reviewed limits (10 total
  events, 300-second whole-run budget, 60-second cleanup reserve, existing delivery
  budgets and metadata policy). Any modification requires another explicit review.
- Exact account/profile/region/instance/remote port and SSM destination binding,
  baseline/recovery digest, host alias, trial generation, absolute new state path,
  Windows identity binding and approval-journal identity. The quiet window must be
  affirmatively confirmed in the separately reviewed runner approval.
- Authorization of precisely collection, AWS transmission and native capture gates,
  for this one process/trial. No wildcard destinations, reusable enabled source
  tree, environment override, execution-policy change or continuous mode.

Production must recheck the same file/hash, code and destination bindings before
each protected operation. Capture/delivery use the earlier of the approval expiry,
240-second work deadline, native deadline and delivery deadline. Cleanup has only
the remainder of the original 300-second deadline, never a renewed timer. Revocation
or expiration must stop new work immediately; no replacement sample or directory.

## Durable one-use admission and replay defense

Use a separately approved existing protected NTFS approval-journal parent outside
Git and outside the fresh capture-state directory. It does not exist by virtue of
this design and must not be provisioned as an execution side effect. Before any
authorization, atomically CREATE_NEW a consumed record for the approval identifier
and for the exact trial identity (state path, alias/generation and destination).
Durably flush the records before granting a lease. Failure creating/flushing any
record consumes any record already created and grants no lease. Never remove or
reset consumed records on success, failure, interruption or rollback.

The trial identity claim prevents a newly issued approval ID from reusing the same
trial. The actual collector additionally rejects every existing state directory.
Commit a separate durable capture-started claim before granting the single native
capture capability; claim failure or reuse revokes the entire lease. An uncertain
capture cannot be replayed. A hard kill burns the approval and leaves the outbox/
claims intact. Recovery, if separately approved, may reconcile/drain original saved
payloads only; it cannot rearm capture or reset counters.

The Python model uses exclusive files, fsync and a directory fsync in a temporary
POSIX test directory. Native Windows CREATE_NEW, write-through/flush durability,
reparse/owner/DACL validation and cross-process races require a future reviewed
implementation and native tests. These synthetic results do not prove NTFS behavior.

## Process and native gate leases

Prefer opaque process-local authorization capabilities checked by each of the
three gate functions; preserve their committed disabled declarations. The Python
collection and transmission guards must require the same live, unconsumed lease,
approved hashes and destination, not mutable boolean assignments or CLI flags.
All AWS delivery still goes through the existing owned private SSM tunnel.

The independent PowerShell entry point must validate a one-operation capability
from its admitted parent before authorizing preflight or capture. The proposed
transport is a private Windows named pipe restricted to the approved operator
identity, with authenticated parent/child PID checks and a fresh challenge bound
to approval hash, script hash, trial identity, phase and expiry. Challenge material
must never be a reusable file, environment variable, command-line secret or log.
Each preflight capability is phase-specific; exactly one capture capability is
durably consumed. Native code checks lease liveness/expiry before every ReadEvent,
retains its Stopwatch/read timeout and parent subprocess deadline, and disposes
reader/event handles on revocation. Parent death closes the broker; a child must
fail closed on broker loss. No service, task, port exposure or enabled copy is added.

This IPC proposal has **not** been implemented or tested against Windows. A future
native implementation must prove peer authentication, replay rejection, expiry,
parent death and no second read on cancellation with fabricated records before
reviewing any real-event approval. The model represents the native gate by a fake
dictionary entry; it cannot launch PowerShell or inspect Windows tokens/events.

## Automatic deactivation and cleanup

Every operation checks the lease immediately before side effects; expiry/hash or
destination failure permanently revokes it. A monotonic watchdog must revoke work
capabilities even while an operation blocks. The scope's finally path closes the
broker, revokes every work capability and disarms on normal exit, exceptions,
SystemExit and interruption. Same-account code tampering or an unresponsive OS is
outside a file hash's protection; preserve the existing trusted-operator boundary.

Retain a distinct cleanup-only capability for already-owned session/command/process
identifiers; it permits cancellation/termination only within the original remaining
whole-run budget. It cannot read Security events, POST data, create a tunnel or
start another capture. After cleanup, revoke it as well. Cleanup failure suppresses
success and preserves protected identifiers and durable state for operator review.
Hard-kill reconciliation never automatically rearms gates.

## Executable synthetic model and tests

[Model](../tests/phase3e_activation_model.py) and
[tests](../tests/test_phase3e_activation.py) accept only scope
`phase3e-activation-design-synthetic-v1`, `synthetic=true`, a fabricated zero-account
destination, fabricated code and a temporary claim directory. Such approvals cannot
pass production's `phase3e-one-shot-v2` admission. No production setter, launcher,
IPC adapter, timer, socket or AWS client exists in the model. Its fake gates are
disarmed by context exit and failing operation checks; future watchdog/IPC behavior
is specified above and is not claimed as implemented by those tests.

Tests cover exact bytes and modified hashes, expiry/future/invalid windows, duplicate
JSON keys, malformed/oversized/missing/symlink files, code/destination mismatch,
sequential and concurrent replay, trial reuse under another approval ID, interruption
before/during capture, second-capture rejection, monotonic expiry despite wall-clock
rollback, claim-flush failure, and automatic deactivation on every modeled exit.
They assert the real gate values remain false. The existing complete synthetic
collector suites test durable outbox/latch/checkpoint/receipt preservation separately.

Review this design, then separately authorize its production implementation and
resulting hashes. Design approval alone is neither live activation nor permission
to create an executable approval file, journal, Windows directory or collector state.
