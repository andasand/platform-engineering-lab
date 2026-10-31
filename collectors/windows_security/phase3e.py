"""One-shot Phase 3E orchestration. No gate is enabled here; no automatic recovery."""
import argparse
from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import re
import time

from . import windows_events as win
from .collector import BeforeDelivery, UncertainDelivery
from .phase3b import bind_delivery

MAX_EVENTS = 10
MAX_POSTS = 50
MAX_ATTEMPTS = 5
DELIVERY_SECONDS = 60
RUN_SECONDS = 300
CLEANUP_RESERVE_SECONDS = 60
PAYLOAD_FIELDS = {'source_event_id', 'timestamp', 'service', 'event_type', 'severity', 'source_ip', 'username', 'message'}
STOP_CODES = {'preflight_failed', 'state_exists', 'baseline_changed', 'source_validation_failed',
              'privacy_failed', 'destination_mismatch', 'recovery_failed', 'delivery_deadline',
              'delivery_budget', 'ack_mismatch', 'delivery_uncertain', 'delivery_blocked',
              'verification_failed', 'duplicate_incomplete', 'interrupted', 'state_failed', 'cleanup_failed', 'run_deadline'}


class StopTrial(Exception):
    pass


def require(condition, code):
    if not condition:
        raise StopTrial(code)


class RunDeadline:
    """One monotonic budget: 240s work, then at most 60s reserved cleanup."""
    def __init__(self, clock):
        self.clock = clock
        self.end = clock() + RUN_SECONDS
        self.work_end = self.end - CLEANUP_RESERVE_SECONDS

    def remaining(self, maximum=RUN_SECONDS, *, cleanup=False):
        value = (self.end if cleanup else self.work_end) - self.clock()
        require(value > 0, 'run_deadline')
        return min(maximum, value)


def utc_wire(value):
    require(value.tzinfo is not None and value.utcoffset() is not None, 'source_validation_failed')
    return value.astimezone(timezone.utc).strftime('%Y-%m-%dT%H:%M:%S.') + f'{value.microsecond:06d}0Z'


def payload_valid(payload, synthetic=False):
    if not isinstance(payload, dict) or set(payload) != PAYLOAD_FIELDS:
        return False
    key = payload.get('source_event_id')
    if not isinstance(key, str) or not re.fullmatch(r'winsec:v1:[a-f0-9]{64}', key):
        return False
    prefix = 'Synthetic Windows Security event ' if synthetic else 'Windows Security event '
    for event_id, (kind, severity) in win.EVENTS.items():
        if payload.get('event_type') == kind:
            return (payload.get('severity') == severity and payload.get('service') == 'windows-security-collector'
                    and payload.get('username') is None and payload.get('source_ip') is None
                    and payload.get('message') == f'{prefix}{event_id}; source_event_key={key[10:]}'
                    and isinstance(payload.get('timestamp'), str)
                    and bool(re.fullmatch(r'\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{6})?Z', payload['timestamp'])))
    return False


def save(box, name, value):
    with box.db:
        box.db.execute('INSERT INTO trial VALUES (?,?) ON CONFLICT(name) DO UPDATE SET value=excluded.value',
                       (name, json.dumps(value, sort_keys=True)))


def ack_valid(reply, payload):
    return (isinstance(reply, dict) and reply.get('status') == 'stored'
            and type(reply.get('event_id')) is int and reply['event_id'] > 0
            and all(reply.get(k) == payload[k] for k in ('source_event_id', 'service', 'event_type', 'severity')))


class BudgetSender:
    """All HTTP work is delegated with a shrinking timeout, ledger before POST."""
    def __init__(self, box, backend, clock):
        self.box, self.backend, self.clock = box, backend, clock
        self.deadline = None
        self.fatal = None
        self.proof = False

    def remaining(self):
        budget = getattr(self.backend, 'run_budget', None)
        available = budget.remaining(10.0) if budget is not None else 10.0
        if self.deadline is None:
            return available
        remaining = self.deadline - self.clock()
        require(remaining > 0, 'delivery_deadline')
        return min(available, remaining)

    def idempotency_ready(self):
        try:
            self.backend.deadline = self.deadline
            require(self.backend.sender_ready(self.remaining()) is True, 'preflight_failed')
            return True
        except Exception:
            self.fatal = 'preflight_failed'
            raise

    def __call__(self, payload):
        try:
            require(payload_valid(payload, self.backend.synthetic), 'privacy_failed')
            if self.deadline is None:
                self.deadline = self.clock() + DELIVERY_SECONDS
            self.backend.deadline = self.deadline
            timeout = self.remaining()
            # Re-read committed payload and binding before *every* POST, including proof.
            row = self.box.db.execute('SELECT payload FROM outbox WHERE event_key=?', (payload['source_event_id'][10:],)).fetchone()
            require(row is not None and json.loads(row[0]) == payload, 'privacy_failed')
            from .ssm_transport import ACCOUNT, REGION, INSTANCE, REMOTE_PORT
            destination = ':'.join(('ssm', ACCOUNT, REGION, INSTANCE, str(REMOTE_PORT)))
            require([r[0] for r in self.box.db.execute('SELECT destination FROM delivery_binding')] == [destination], 'destination_mismatch')
            with self.box.db:
                total = self.box.db.execute('SELECT count(*) FROM post_ledger').fetchone()[0]
                used = self.box.db.execute('SELECT count(*) FROM post_ledger WHERE source_event_id=?', (payload['source_event_id'],)).fetchone()[0]
                require(total < MAX_POSTS and used < MAX_ATTEMPTS, 'delivery_budget')
                self.box.db.execute('INSERT INTO post_ledger(source_event_id,kind) VALUES (?,?)',
                                    (payload['source_event_id'], 'proof' if self.proof else 'delivery'))
            reply = self.backend.send(payload, min(timeout, self.remaining()))
            require(ack_valid(reply, payload), 'ack_mismatch')
            return reply
        except (BeforeDelivery, UncertainDelivery, TimeoutError, ConnectionError):
            raise
        except Exception as exc:
            self.fatal = str(exc) if isinstance(exc, StopTrial) else 'delivery_uncertain'
            raise


def run_trial(state_dir, host_alias, generation, backend, *, clock=time.monotonic,
              wall_clock=time.time, sleep=time.sleep, now=lambda: datetime.now(timezone.utc)):
    """The backend is injectable for fabricated tests; the CLI only uses LiveBackend.

    Reject all existing directories. No resume/capture-again mode is implemented.
    The trial ledger and outbox remain for separately authorized recovery.
    """
    report = dict(status='stopped', stop_reason='preflight_failed', cleanup_ok=False,
                  capture_complete=False, duplicate_verified=False, baseline_verified=False,
                  counts={str(k): dict(read=0, staged=0, acked=0, verified=0) for k in win.EVENTS},
                  posts=0)
    box = None
    lock = None
    stage = 'preflight_failed'
    budget = RunDeadline(clock)
    backend.run_budget = budget
    cleanup_phase = False

    def step(function, *args):
        budget.remaining()
        value = function(*args)
        budget.remaining()
        return value

    try:
        step(backend.authorize)  # Production: both existing Python gates, no override.
        require(bool(re.fullmatch(r'[a-z0-9-]{1,48}', host_alias)), 'preflight_failed')
        require(bool(re.fullmatch(r'phase3e-[a-z0-9-]{1,40}', generation)), 'preflight_failed')
        path = Path(state_dir)
        require(not path.exists() and not path.is_symlink(), 'state_exists')
        step(backend.local_preflight, path)
        step(backend.check_identity, host_alias, generation)
        budget.remaining()
        path.mkdir(mode=0o700)  # Atomic exclusive creation; never mkdir(exist_ok=True).
        step(backend.check_state_access, path)
        lock = os.open(path / 'collector.lock', os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        box = win.open_outbox(path / 'outbox.sqlite3', synthetic=backend.synthetic)
        # No unbounded lock retry or SQL loop; never interrupt an atomic commit.
        box.db.execute('PRAGMA busy_timeout=1000')
        box.db.set_progress_handler(lambda: int(clock() >= (budget.end if cleanup_phase else budget.work_end)), 1000)
        box.db.executescript('CREATE TABLE trial(name TEXT PRIMARY KEY,value TEXT NOT NULL);'
                             'CREATE TABLE post_ledger(id INTEGER PRIMARY KEY,source_event_id TEXT NOT NULL,kind TEXT NOT NULL);')
        save(box, 'capture_started', False)
        save(box, 'capture_complete', False)
        bind_delivery(box, 'ssm')
        baseline = step(backend.preflight)  # All readiness checks before capture.
        save(box, 'baseline', baseline)
        save(box, 'preflight_complete', True)
        cutoff = now()
        upper, lower = utc_wire(cutoff), utc_wire(cutoff - timedelta(hours=24))
        save(box, 'cutoff_utc', upper)
        stage = 'source_validation_failed'
        budget.remaining()
        save(box, 'capture_started', True)  # FULL synchronous commit before the API call.
        records = step(backend.capture, upper, MAX_EVENTS)
        require(isinstance(records, list) and len(records) <= MAX_EVENTS, stage)
        for row in records:
            budget.remaining()
            m = row['metadata']
            require(m['provider'] == win.PROVIDER and m['channel'] == 'Security'
                    and type(m['event_id']) is int and m['event_id'] in win.EVENTS
                    and isinstance(m['timestamp'], str)
                    and bool(re.fullmatch(r'\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{7}Z', m['timestamp']))
                    and lower <= m['timestamp'] <= upper
                    and (m['event_id'] != 4688 or 'logon_type' not in m), stage)
            require(m['event_id'] != 4624 or m.get('logon_type') in (2, 7, 10, 11), stage)
            report['counts'][str(m['event_id'])]['read'] += 1
        budget.remaining()
        count = win.stage_metadata_batch(box, records, host_alias, generation, synthetic=backend.synthetic)
        require(count == len(records), stage)
        if count:
            cursor = box.db.execute('SELECT record_id FROM source_cursors').fetchall()
            checkpoint = box.db.execute('SELECT record_id FROM checkpoints').fetchall()
            require(len(cursor) == len(checkpoint) == 1 and tuple(cursor[0]) == tuple(checkpoint[0]), stage)
        save(box, 'capture_complete', True)
        report['capture_complete'] = True
        records = None
        payloads = [json.loads(row[0]) for row in box.db.execute('SELECT payload FROM outbox ORDER BY rowid')]
        require(all(payload_valid(p, backend.synthetic) for p in payloads), 'privacy_failed')
        require(len({p['source_event_id'] for p in payloads}) == count, stage)
        kind_to_id = {spec[0]: str(key) for key, spec in win.EVENTS.items()}
        for p in payloads:
            report['counts'][kind_to_id[p['event_type']]]['staged'] += 1
        stage = 'baseline_changed'
        step(backend.before_delivery, baseline, payloads)  # Exact baseline and all K absent.
        if not count:
            report.update(status='inconclusive_no_events', stop_reason='none', baseline_verified=True)
        else:
            stage = 'delivery_uncertain'
            sender = BudgetSender(box, backend, clock)
            while box.summary() != {'acked': count}:
                sender.remaining()
                box.flush(sender, batch_size=1, max_attempts=MAX_ATTEMPTS, max_bytes=65536, clock=wall_clock)
                if sender.fatal:
                    raise StopTrial(sender.fatal)
                summary = box.summary()
                require(not summary.get('blocked'), 'delivery_blocked')
                require(not summary.get('unknown'), 'delivery_uncertain')
                if summary != {'acked': count}:
                    sleep(min(0.25, sender.remaining()))
            receipts = {json.loads(row['payload'])['source_event_id']: row['receipt']
                        for row in box.db.execute('SELECT payload,receipt FROM outbox')}
            for p in payloads:
                report['counts'][kind_to_id[p['event_type']]]['acked'] += 1
            stage = 'verification_failed'
            first = step(backend.verify, baseline, payloads, receipts)
            proof = next((p for p in payloads if box.db.execute('SELECT count(*) FROM post_ledger WHERE source_event_id=?', (p['source_event_id'],)).fetchone()[0] < MAX_ATTEMPTS), None)
            require(proof is not None, 'duplicate_incomplete')
            sender.proof = True
            stage = 'duplicate_incomplete'
            reply = sender(proof)  # Exact durable body; never un-ACK or recapture.
            require(reply['event_id'] == receipts[proof['source_event_id']], 'ack_mismatch')
            second = step(backend.verify, baseline, payloads, receipts)
            require(first == second, 'verification_failed')  # No changed/extra rows on replay.
            report.update(status='success', stop_reason='none', duplicate_verified=True, baseline_verified=True)
            for p in payloads:
                report['counts'][kind_to_id[p['event_type']]]['verified'] += 1
    except (KeyboardInterrupt, SystemExit):
        report['stop_reason'] = 'interrupted'
    except StopTrial as exc:
        report['stop_reason'] = str(exc) if str(exc) in STOP_CODES else stage
    except Exception:
        report['stop_reason'] = 'run_deadline' if clock() >= budget.work_end else stage
    finally:
        cleanup_phase = True
        evidence_ok = True
        try:
            budget.remaining(cleanup=True)
            # Save owned identifiers before bounded teardown consumes the budget.
            tunnel = getattr(backend, 'tunnel', None)
            owned = dict(command_id=getattr(backend, 'command_id', None),
                         pending_session=getattr(tunnel, 'session_id', None),
                         pending_port=getattr(tunnel, 'port', None),
                         process_id=getattr(getattr(tunnel, 'process', None), 'pid', None))
            owned = {k: v for k, v in owned.items() if type(v) in (str, int)}
            if box is not None and owned:
                save(box, 'cleanup_reconciliation', owned)
        except BaseException:
            evidence_ok = False
        try:
            # Teardown must still run if recording reconciliation failed.
            require(backend.close() is True, 'cleanup_failed')
            budget.remaining(cleanup=True)
            require(evidence_ok, 'cleanup_failed')
            report['cleanup_ok'] = True
        except BaseException:
            report.update(status='stopped', stop_reason='cleanup_failed', cleanup_ok=False)
        if box is not None:
            try:
                budget.remaining(cleanup=True)
                reconciliation = {k: getattr(backend, k) for k in ('pending_session', 'pending_port', 'command_id') if getattr(backend, k, None)}
                if reconciliation:
                    save(box, 'cleanup_reconciliation', reconciliation)
                elif report['cleanup_ok']:
                    save(box, 'cleanup_reconciliation', {})
                report['posts'] = box.db.execute('SELECT count(*) FROM post_ledger').fetchone()[0]
                # ACK counts also survive a stopped/partial trial.
                for key in report['counts']:
                    report['counts'][key]['acked'] = 0
                mapping = {spec[0]: str(key) for key, spec in win.EVENTS.items()}
                for row in box.db.execute("SELECT payload FROM outbox WHERE state='acked'"):
                    p = json.loads(row[0])
                    report['counts'][mapping[p['event_type']]]['acked'] += 1
                save(box, 'summary', report)
            except Exception:
                report.update(status='stopped', stop_reason='state_failed')
            try:
                box.close()
            except Exception:
                report.update(status='stopped', stop_reason='cleanup_failed', cleanup_ok=False)
        if lock is not None:
            try:
                os.close(lock)  # Keep the latch/lock file as retained trial evidence.
            except Exception:
                report.update(status='stopped', stop_reason='cleanup_failed', cleanup_ok=False)
        if clock() >= budget.end:
            report.update(status='stopped', stop_reason='run_deadline', cleanup_ok=False)
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--state-dir', required=True, type=Path)
    parser.add_argument('--host-alias', required=True)
    parser.add_argument('--generation', required=True)
    parser.add_argument('--approval', required=True, type=Path)
    parser.add_argument('--approval-sha256', required=True)
    args = parser.parse_args()
    from .phase3e_live import LiveBackend
    backend = LiveBackend(args.approval, args.approval_sha256)
    result = run_trial(args.state_dir, args.host_alias, args.generation, backend)
    print(json.dumps(result, sort_keys=True))
    return 0 if result['status'] == 'success' else 2


if __name__ == '__main__':
    raise SystemExit(main())
