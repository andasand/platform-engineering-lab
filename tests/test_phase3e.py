"""Phase 3E: fabricated sources, in-memory transport, disposable SQLite only."""
import copy
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import sqlite3
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import MagicMock, Mock, patch

from collectors.windows_security import phase3e as trial
from collectors.windows_security import phase3e_live as live
from collectors.windows_security import windows_events as win
from collectors.windows_security.collector import SyntheticReceiver, BeforeDelivery, PermanentRejection
from collectors.windows_security.local_transport import LocalHttpSender

NOW = datetime(2026, 10, 30, 20, tzinfo=timezone.utc)


def record(n, event_id=None):
    event_id = event_id or (4624, 4625, 4688)[(n - 1) % 3]
    metadata = dict(channel='Security', provider=win.PROVIDER, event_id=event_id, record_id=n,
                    timestamp='2026-10-30T19:00:00.1234567Z')
    if event_id != 4688:
        metadata['logon_type'] = 2
    return dict(metadata=metadata, bookmark=f'<BookmarkList><Bookmark Channel="Security" RecordId="{n}"/></BookmarkList>')


class Clock:
    value = 0
    def __call__(self): return self.value
    def sleep(self, amount): self.value += amount


class FakeBackend:
    synthetic = True
    def __init__(self, folder, count=3):
        self.receiver = SyntheticReceiver(Path(folder) / 'receiver.sqlite3')
        self.records = [record(n) for n in range(1, count + 1)]
        self.calls = []
        self.posts = []
        self.fail_preflight = None
        self.capture_fault = self.send_fault = None
        self.cleanup_ok = True
        self.ready = True
        self.proof_bad_ack = False
        self.verifications = 0
        self.deadline = None

    def authorize(self): self.calls.append('authorize')
    def local_preflight(self, path): self.calls.append('local')
    def check_identity(self, alias, generation): self.calls.append('binding')
    def check_state_access(self, path): self.calls.append('acl')
    def preflight(self):
        for step in ('destination', 'online', 'tunnel', 'ready', 'database', 'recovery'):
            self.calls.append(step)
            if self.fail_preflight == step:
                raise RuntimeError('SECRET_CANARY')
        return {'baseline': 'fabricated'}
    def capture(self, cutoff, limit):
        self.calls.append('capture')
        assert cutoff == '2026-10-30T20:00:00.0000000Z' and limit == 10
        if self.capture_fault: raise self.capture_fault
        return copy.deepcopy(self.records)
    def before_delivery(self, baseline, payloads): self.calls.append('baseline_recheck')
    def sender_ready(self, timeout):
        assert 0 < timeout <= 10
        return self.ready
    def send(self, payload, timeout):
        assert 0 < timeout <= 10
        self.posts.append(copy.deepcopy(payload))
        if self.send_fault:
            self.send_fault(payload)
        reply = self.receiver(payload)
        reply.update({k: payload[k] for k in ('service', 'event_type', 'severity')})
        if self.proof_bad_ack and self.verifications:
            reply['event_id'] += 100
        return reply
    def verify(self, baseline, payloads, receipts):
        self.calls.append('verify')
        self.verifications += 1
        assert self.receiver.db.execute('SELECT count(*) FROM received').fetchone()[0] == len(payloads)
        for p in payloads:
            row = self.receiver.db.execute('SELECT id,payload FROM received WHERE source_event_id=?', (p['source_event_id'],)).fetchone()
            assert row[0] == receipts[p['source_event_id']] and json.loads(row[1]) == p
        return [dict(id=n, digest='fabricated') for n in receipts.values()]
    def close(self):
        self.calls.append('close')
        return self.cleanup_ok


class OneShotTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.path = Path(self.temp.name) / 'new-run'
        self.backend = FakeBackend(self.temp.name)
        self.addCleanup(self.backend.receiver.close)
        self.clock = Clock()

    def run_trial(self):
        return trial.run_trial(self.path, 'trial-host', 'phase3e-fabricated', self.backend,
                               clock=self.clock, wall_clock=self.clock, sleep=self.clock.sleep, now=lambda: NOW)

    def state(self):
        return sqlite3.connect(self.path / 'outbox.sqlite3')

    def test_success_preflight_order_ten_records_and_duplicate_without_recapture(self):
        self.backend.records = [record(n) for n in range(1, 11)]
        result = self.run_trial()
        self.assertEqual(result['status'], 'success', result)
        self.assertTrue(result['duplicate_verified'] and result['cleanup_ok'])
        self.assertEqual(result['posts'], 11)
        self.assertEqual(self.backend.calls.count('capture'), 1)
        self.assertLess(self.backend.calls.index('recovery'), self.backend.calls.index('capture'))
        self.assertLess(self.backend.calls.index('capture'), self.backend.calls.index('baseline_recheck'))
        self.assertEqual(sum(c['read'] for c in result['counts'].values()), 10)
        self.assertEqual(sum(c['verified'] for c in result['counts'].values()), 10)
        self.assertEqual(self.backend.posts[0], self.backend.posts[-1])
        self.assertNotIn('winsec:', json.dumps(result))
        self.assertNotIn('2026-', json.dumps(result))
        with self.state() as db:
            self.assertEqual(json.loads(db.execute("SELECT value FROM trial WHERE name='summary'").fetchone()[0]), result)
            self.assertEqual(db.execute('SELECT count(*) FROM checkpoints').fetchone()[0], 1)
            self.assertEqual(db.execute('SELECT count(*) FROM source_cursors').fetchone()[0], 1)

    def test_each_preflight_failure_prevents_capture_and_cleans_partial_resources(self):
        for step in ('destination', 'online', 'tunnel', 'ready', 'database', 'recovery'):
            self.path = Path(self.temp.name) / step
            self.backend.calls.clear(); self.backend.fail_preflight = step
            result = self.run_trial()
            self.assertEqual(result['status'], 'stopped')
            self.assertEqual(result['stop_reason'], 'preflight_failed')
            self.assertTrue(result['cleanup_ok'])
            self.assertNotIn('capture', self.backend.calls)
            self.assertEqual(self.backend.posts, [])
            self.assertNotIn('SECRET_CANARY', json.dumps(result))

    def test_existing_or_legacy_directory_rejected_without_modification(self):
        self.path.mkdir()
        data = self.path / 'legacy.sqlite3'
        data.write_bytes(b'fabricated legacy bytes')
        before = data.read_bytes()
        result = self.run_trial()
        self.assertEqual(result['stop_reason'], 'state_exists')
        self.assertEqual(data.read_bytes(), before)
        self.assertEqual(list(self.path.iterdir()), [data])
        self.assertNotIn('local', self.backend.calls)

    def test_over_limit_and_invalid_metadata_stop_before_delivery(self):
        cases = [[record(n) for n in range(1,12)], [record(1)], [record(1)], [record(1)], [record(1,4688)]]
        cases[1][0]['metadata']['logon_type'] = 3
        cases[2][0]['metadata']['timestamp'] = '2026-10-30T20:00:00.0000001Z'
        cases[3][0]['metadata']['username'] = 'SECRET_CANARY'
        cases[4][0]['metadata']['logon_type'] = 2
        for n, records in enumerate(cases):
            self.path = Path(self.temp.name) / f'case-{n}'
            self.backend.records = records
            result = self.run_trial()
            self.assertEqual(result['stop_reason'], 'source_validation_failed')
            self.assertEqual(result['posts'], 0)
            self.assertNotIn(b'SECRET_CANARY', (self.path / 'outbox.sqlite3').read_bytes())

    def test_zero_and_single_id_samples_are_valid(self):
        for count in (0, 1, 10):
            self.path = Path(self.temp.name) / f'only-process-{count}'
            self.backend.records = [record(n,4688) for n in range(1,count+1)]
            self.backend.posts.clear(); self.backend.verifications = 0
            self.backend.receiver.db.execute('DELETE FROM received'); self.backend.receiver.db.commit()
            result = self.run_trial()
            self.assertEqual(result['status'], 'success' if count else 'inconclusive_no_events')
            self.assertEqual(result['counts']['4624']['read'], 0)
            self.assertEqual(result['counts']['4688']['read'], count)
            self.assertEqual(result['posts'], count+1 if count else 0)

    def test_lost_ack_retries_durable_payload_and_returns_original_receipt(self):
        self.backend.records = [record(1)]
        self.backend.receiver.failure = 'after-commit'
        result = self.run_trial()
        self.assertEqual(result['status'], 'success', result)
        self.assertEqual(result['posts'], 3)
        self.assertEqual(len({json.dumps(p,sort_keys=True) for p in self.backend.posts}), 1)
        self.assertEqual(self.backend.calls.count('capture'), 1)

    def test_retry_exhaustion_is_bounded_and_preserves_queue(self):
        self.backend.records = [record(1)]
        def fail(_): raise BeforeDelivery('SECRET_CANARY')
        self.backend.send_fault = fail
        result = self.run_trial()
        self.assertEqual(result['stop_reason'], 'delivery_blocked')
        self.assertEqual(result['posts'], 5)
        with self.state() as db:
            self.assertEqual(db.execute('SELECT state,attempts FROM outbox').fetchone(), ('blocked',5))
        self.assertEqual(self.backend.calls.count('capture'), 1)

    def test_interrupted_capture_latch_rejects_all_reruns(self):
        self.backend.capture_fault = KeyboardInterrupt()
        result = self.run_trial()
        self.assertEqual(result['stop_reason'], 'interrupted')
        with self.state() as db:
            self.assertEqual(json.loads(db.execute("SELECT value FROM trial WHERE name='capture_started'").fetchone()[0]), True)
            self.assertEqual(json.loads(db.execute("SELECT value FROM trial WHERE name='capture_complete'").fetchone()[0]), False)
        before = (self.path / 'outbox.sqlite3').read_bytes()
        second = self.run_trial()
        self.assertEqual(second['stop_reason'], 'state_exists')
        self.assertEqual((self.path / 'outbox.sqlite3').read_bytes(), before)
        self.assertEqual(self.backend.calls.count('capture'),1)

    def test_interrupted_post_keeps_sending_state_and_original_key(self):
        def interrupt(p):
            self.backend.receiver(p)
            raise KeyboardInterrupt()
        self.backend.send_fault = interrupt
        result = self.run_trial()
        self.assertEqual(result['stop_reason'], 'interrupted')
        self.assertTrue(result['cleanup_ok'])
        with self.state() as db:
            self.assertEqual(db.execute('SELECT state FROM outbox LIMIT 1').fetchone()[0], 'sending')
            self.assertEqual(db.execute('SELECT count(*) FROM post_ledger').fetchone()[0], 1)

    def test_duplicate_mismatched_receipt_stops_without_unacking_saved_event(self):
        self.backend.proof_bad_ack = True
        result = self.run_trial()
        self.assertEqual(result['stop_reason'], 'ack_mismatch')
        self.assertFalse(result['duplicate_verified'])
        with self.state() as db:
            self.assertEqual(db.execute("SELECT count(*) FROM outbox WHERE state='acked'").fetchone()[0],3)

    def test_cleanup_failure_cannot_report_success(self):
        self.backend.cleanup_ok = False
        result = self.run_trial()
        self.assertEqual(result['status'], 'stopped')
        self.assertEqual(result['stop_reason'], 'cleanup_failed')
        self.assertFalse(result['cleanup_ok'])

    def test_deadline_prevents_second_post(self):
        def slow(_): self.clock.sleep(61)
        self.backend.send_fault = slow
        result = self.run_trial()
        self.assertEqual(result['stop_reason'], 'delivery_deadline')
        self.assertEqual(result['posts'], 1)

    def test_changed_baseline_and_failed_verification_are_not_ignored(self):
        self.backend.before_delivery = Mock(side_effect=RuntimeError('SECRET_CANARY'))
        result = self.run_trial()
        self.assertEqual(result['stop_reason'], 'baseline_changed')
        self.assertEqual(result['posts'],0)
        self.path = Path(self.temp.name) / 'verification-case'
        self.backend.before_delivery = Mock()
        self.backend.verify = Mock(side_effect=RuntimeError('SECRET_CANARY'))
        result = self.run_trial()
        self.assertEqual(result['stop_reason'], 'verification_failed')
        self.assertEqual(result['posts'],3)
        self.assertNotIn('SECRET_CANARY',json.dumps(result))

    def test_global_post_budget_and_no_duplicate_budget_overrun(self):
        self.backend.records = [record(1)]
        calls = 0
        def fail_four(_):
            nonlocal calls
            calls += 1
            if calls <= 4: raise BeforeDelivery()
        self.backend.send_fault = fail_four
        result = self.run_trial()
        self.assertEqual(result['stop_reason'], 'duplicate_incomplete')
        self.assertEqual(result['posts'],5)
        with self.state() as db:
            self.assertEqual(db.execute("SELECT count(*) FROM post_ledger WHERE kind='proof'").fetchone()[0],0)

    def test_global_fifty_post_budget_rejects_before_network(self):
        self.assertEqual(self.run_trial()['status'],'success')
        box=win.open_outbox(self.path/'outbox.sqlite3')
        try:
            with box.db:
                box.db.execute('DELETE FROM post_ledger')
                box.db.executemany('INSERT INTO post_ledger(source_event_id,kind) VALUES (?,?)', [('fabricated-other-key','delivery')]*50)
            p=json.loads(box.db.execute('SELECT payload FROM outbox LIMIT 1').fetchone()[0])
            sender=trial.BudgetSender(box,self.backend,self.clock)
            before=len(self.backend.posts)
            with self.assertRaisesRegex(trial.StopTrial,'delivery_budget'): sender(p)
            self.assertEqual(len(self.backend.posts),before)
        finally:
            box.close()


class AdapterSafetyTests(unittest.TestCase):
    def test_manifest_pins_code_scope_and_destination_without_gate_override(self):
        with tempfile.TemporaryDirectory() as folder:
            path=Path(folder)/'approval.json'
            approval=dict(scope='phase3e-one-shot-v1',max_events=10,quiet_window_confirmed=True,
                          destination=dict(account=live.ssm.ACCOUNT,region=live.ssm.REGION,instance=live.ssm.INSTANCE,port=8002,profile=live.ssm.PROFILE),
                          code_sha256={name:live.file_hash(live.ROOT/name) for name in live.CODE_FILES})
            def check(a):
                path.write_text(json.dumps(a))
                backend=live.LiveBackend(path,live.file_hash(path))
                backend.authorize()
                return backend
            # Scoped mocks of gates/platform only; no Native/AWS method can run.
            with patch.object(live.win,'require_real_approval'),patch.object(live.ssm,'require_aws_approval'),patch.object(live,'os',SimpleNamespace(name='nt')):
                self.assertEqual(check(approval).approval,approval)
                bad=copy.deepcopy(approval);bad['max_events']=11
                with self.assertRaises(trial.StopTrial):check(bad)
                bad=copy.deepcopy(approval);bad['destination']['account']='wrong'
                with self.assertRaises(trial.StopTrial):check(bad)
                bad=copy.deepcopy(approval);bad['code_sha256'][live.CODE_FILES[0]]='a'*64
                with self.assertRaises(trial.StopTrial):check(bad)
                backend=live.LiveBackend(path,'b'*64)
                with self.assertRaises(trial.StopTrial):backend.authorize()

    def test_real_preflight_validates_recovery_evidence_against_observed_baseline(self):
        observed=dict(records=[dict(id=n,digest='a'*64) for n in live.BASELINE_IDS],count=7,column_ok=True,constraint_ok=True,sequence=13,
                      revision=live.REVISION,scrapes_ok=True,api_sha256='b'*64,schema_sha256='c'*64,trial={},
                      services=[dict(name=n,status='running',health='healthy') for n in ('postgres','eventflow','log-ingestor','prometheus','grafana')])
        with tempfile.TemporaryDirectory() as folder:
            archive=Path(folder)/'approved.cms';archive.write_bytes(b'fabricated encrypted archive')
            evidence=Path(folder)/'restore.json'
            evidence.write_text(json.dumps(dict(isolated_restore_verified=True,baseline_sha256=live.baseline_digest(observed),archive_sha256=live.file_hash(archive))))
            recovery=dict(encrypted=True,isolated_restore_verified=True,baseline_sha256=live.baseline_digest(observed),archive_path=str(archive),archive_sha256=live.file_hash(archive),restore_evidence_path=str(evidence),restore_evidence_sha256=live.file_hash(evidence))
            backend=live.LiveBackend(Path('unused'),'a'*64)
            backend.approval=dict(baseline=live.stable_baseline(observed),recovery=recovery)
            def aws(*args):
                if args[0]=='sts':return {'Account':live.ssm.ACCOUNT}
                return {'InstanceInformationList':[dict(InstanceId=live.ssm.INSTANCE,PingStatus='Online')]}
            sender=Mock();sender.http.request.return_value={'status':'healthy'};sender.idempotency_ready.return_value=True
            tunnel=MagicMock(spec=live.ssm.SsmTunnel,port=18002)
            with patch.object(backend,'aws',side_effect=aws),patch.object(backend,'remote',return_value=observed),patch.object(live.ssm,'SsmTunnel',return_value=tunnel),patch.object(live.ssm,'SsmSender',return_value=sender):
                self.assertEqual(backend.preflight(),observed)
                backend.approval['recovery']['baseline_sha256']='wrong'
                with self.assertRaisesRegex(trial.StopTrial,'recovery_failed'):backend.preflight()
                self.assertIs(backend._preflight_complete,False)
                backend.approval['recovery']=recovery
                bad=copy.deepcopy(observed);bad['count']=8
                with patch.object(backend,'remote',return_value=bad):
                    with self.assertRaisesRegex(trial.StopTrial,'baseline_changed'):backend.preflight()
                with patch.object(backend,'aws',return_value={'Account':'wrong'}):
                    with self.assertRaisesRegex(trial.StopTrial,'destination_mismatch'):backend.preflight()

    def test_readonly_verifier_rejects_arbitrary_keys_before_sql(self):
        from collectors.windows_security import phase3e_remote as remote
        with patch.object(remote,'command') as command:
            with self.assertRaises(ValueError):remote.snapshot({"'; DROP TABLE x;--":{}})
            command.assert_not_called()

    def test_default_gates_fail_before_io_or_state_creation(self):
        with tempfile.TemporaryDirectory() as folder:
            backend = live.LiveBackend(Path(folder)/'absent.json','a'*64)
            with patch.object(live.subprocess,'run') as process, patch.object(live,'file_hash') as hashes:
                result = trial.run_trial(Path(folder)/'state','fake-host','phase3e-gated',backend)
                process.assert_not_called(); hashes.assert_not_called()
            self.assertEqual(result['stop_reason'],'preflight_failed')
            self.assertEqual(list(Path(folder).iterdir()),[])

    def test_native_capture_is_single_use_and_uses_existing_gated_entrypoint(self):
        backend = live.LiveBackend(Path('unused'),'a'*64)
        with patch.object(backend,'native',return_value=[]) as native:
            with self.assertRaises(trial.StopTrial): backend.capture('2026-10-30T20:00:00.0000000Z',10)
            native.assert_not_called()
            backend._preflight_complete = True  # Synthetic-only setup, no native APIs.
            self.assertEqual(backend.capture('2026-10-30T20:00:00.0000000Z',10),[])
            with self.assertRaises(trial.StopTrial): backend.capture('2026-10-30T20:00:00.0000000Z',10)
            native.assert_called_once_with(dict(phase='3e',cutoff_utc='2026-10-30T20:00:00.0000000Z',limit=10,cursor=None))
        source = Path(win.__file__).with_name('read_security_events.ps1').read_text()
        self.assertLess(source.index('if (-not $Phase3BRealCollectionApproved)'),source.index('Invoke-SecurityTrialCapture'))

    def test_http_deadline_checked_after_listener_work_before_any_network(self):
        sender = LocalHttpSender(18002)
        sender.timeout_provider = Mock(side_effect=trial.StopTrial('delivery_deadline'))
        with patch.object(sender.opener,'open') as network:
            with self.assertRaises(trial.StopTrial): sender({'fabricated':'body'})
            network.assert_not_called()

    def test_remote_baseline_validation_fails_closed(self):
        baseline = dict(records=[dict(id=n,digest='a'*64) for n in live.BASELINE_IDS],count=7,column_ok=True,constraint_ok=True,sequence=13,
                        revision=live.REVISION,scrapes_ok=True,api_sha256='b'*64,schema_sha256='c'*64,trial={},
                        services=[dict(name=n,status='running',health='healthy') for n in ('postgres','eventflow','log-ingestor','prometheus','grafana')])
        live.healthy(baseline)
        for field, value in (('revision','wrong'),('constraint_ok',False),('scrapes_ok',False),('sequence',0)):
            bad=copy.deepcopy(baseline);bad[field]=value
            with self.assertRaises(trial.StopTrial): live.healthy(bad)

    def test_cleanup_cancels_only_own_command_and_retains_failed_session_for_review(self):
        backend=live.LiveBackend(Path('unused'),'a'*64)
        backend.command_id='fabricated-command'
        backend.tunnel=Mock(session_id='fabricated-session')
        backend.tunnel.close.side_effect=RuntimeError('SECRET_CANARY')
        with patch.object(backend,'aws',return_value={}) as aws:
            self.assertFalse(backend.close())
            aws.assert_called_once_with('ssm','cancel-command','--command-id','fabricated-command','--instance-ids',live.ssm.INSTANCE)
        self.assertEqual(backend.pending_session,'fabricated-session')

    def test_cleanup_requires_connection_refusal_and_handles_failed_enter_port(self):
        import errno
        for result, expected in ((errno.ECONNREFUSED,True),(0,False),(errno.ETIMEDOUT,False),(errno.EACCES,False)):
            backend=live.LiveBackend(Path('unused'),'a'*64)
            backend.tunnel=Mock(session_id='fabricated-session',port=18002)
            # _port remains None: simulate __enter__ failing after port reservation.
            probe=MagicMock()
            probe.__enter__.return_value.connect_ex.return_value=result
            with patch.object(live.socket,'socket',return_value=probe):
                self.assertIs(backend.close(),expected)
            if not expected:
                self.assertEqual(backend.pending_port,18002)
                self.assertEqual(backend.pending_session,'fabricated-session')

    def test_cleanup_probe_errors_fail_closed_and_preserve_own_identifiers(self):
        import errno
        backend=live.LiveBackend(Path('unused'),'a'*64)
        backend.tunnel=Mock(session_id='fabricated-session',port=18002)
        backend.tunnel.close.side_effect=KeyboardInterrupt()
        with patch.object(live.socket,'socket',side_effect=OSError(errno.EACCES,'SECRET_CANARY')):
            self.assertFalse(backend.close())
        self.assertEqual(backend.pending_session,'fabricated-session')
        self.assertEqual(backend.pending_port,18002)

    def test_payload_allowlist_and_canonical_timestamp_digest(self):
        p=win.normalize_security_event(dict(record(1)['metadata'],synthetic=True,host_alias='fake',generation='phase3e-fake'))[3]
        self.assertTrue(trial.payload_valid(p,True))
        self.assertFalse(trial.payload_valid(dict(p,username='SECRET_CANARY'),True))
        self.assertFalse(trial.payload_valid(dict(p,command_line='SECRET_CANARY'),True))
        self.assertEqual(live.canonical_payload(p),live.canonical_payload(dict(p,timestamp='2026-10-30T15:00:00.123456-04:00')))


if __name__=='__main__':
    unittest.main()
