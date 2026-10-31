"""Fabricated approval lifecycle only; production gates never change here."""
import copy
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, patch

from collectors.windows_security import windows_events, ssm_transport
from tests.phase3e_activation_model import ActivationModel, DESTINATION, Rejected, SCOPE


class ActivationDesignTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.claims = self.root/'claims'; self.claims.mkdir()
        self.code = self.root/'fabricated.txt'; self.code.write_bytes(b'fabricated-code-only')
        self.path = self.root/'synthetic-approval.json'
        self.now = 1000.0
        self.elapsed = 0.0
        self.approval = dict(scope=SCOPE,synthetic=True,approved=True,approval_id='a'*64,state_id='b'*64,
                             not_before=999,expires_at=1500,destination=DESTINATION.copy(),max_events=10,
                             run_limits=dict(total_seconds=300,cleanup_reserve_seconds=60),
                             code_sha256={'fabricated':hashlib.sha256(self.code.read_bytes()).hexdigest()})
        self.model = self.make_model()

    def make_model(self):
        return ActivationModel(self.claims, {'fabricated':self.code},clock=lambda:self.elapsed,wall_clock=lambda:self.now)

    def write(self, value=None):
        self.path.write_text(json.dumps(self.approval if value is None else value))
        return hashlib.sha256(self.path.read_bytes()).hexdigest()

    def tearDown(self):
        self.assertFalse(windows_events.REAL_COLLECTION_APPROVED)
        self.assertFalse(ssm_transport.AWS_TRANSMISSION_APPROVED)
        self.assertIn('$Phase3BRealCollectionApproved = $false',Path('collectors/windows_security/read_security_events.ps1').read_text())
        self.assertFalse(any(self.model.gates.values.values()))

    def test_exact_synthetic_approval_arms_only_fake_gates_then_disarms(self):
        with self.model.activate(self.path,self.write()) as lease:
            self.assertTrue(all(self.model.gates.values.values()))
            self.assertEqual(lease.capture(lambda:['fabricated']),['fabricated'])
            self.assertEqual(lease.deliver(lambda:'fake receipt',DESTINATION),'fake receipt')
            self.assertFalse(windows_events.REAL_COLLECTION_APPROVED or ssm_transport.AWS_TRANSMISSION_APPROVED)
        with self.assertRaisesRegex(Rejected,'activation_closed'):lease.capture(Mock())

    def test_invalid_expired_future_modified_and_destination_mismatched_approvals(self):
        bad_values=[('scope','phase3e-one-shot-v2'),('synthetic',False),('approved',False),
                    ('expires_at',1000),('not_before',1001),('expires_at',2000),
                    ('expires_at',float('nan')),('max_events',11),('max_events',10.0),('approval_id','../escape'),
                    ('destination',dict(DESTINATION,account='111111111111')),
                    ('destination',dict(DESTINATION,port=8002.0)),
                    ('run_limits',dict(total_seconds=301,cleanup_reserve_seconds=60)),
                    ('run_limits',dict(total_seconds=300.0,cleanup_reserve_seconds=60))]
        for field,value in bad_values:
            with self.subTest(field=field,value=value):
                a=copy.deepcopy(self.approval);a[field]=value
                with self.assertRaises(Rejected):
                    with self.model.activate(self.path,self.write(a)):self.fail('invalid approval armed')
                self.assertEqual(list(self.claims.iterdir()),[])
        expected=self.write();self.path.write_text(self.path.read_text()+' ')
        with self.assertRaisesRegex(Rejected,'approval_modified'):
            with self.model.activate(self.path,expected):self.fail('modified approval armed')
        with self.assertRaises(Rejected):
            with self.model.activate(self.path,'0'*64):self.fail('wrong exact hash armed')

    def test_duplicate_json_keys_oversized_missing_and_symlink_approval_rejected(self):
        for raw in (b'{"scope":"x","scope":"x"}',b'x'*65537,b'not-json'):
            self.path.write_bytes(raw)
            with self.assertRaises(Rejected):
                with self.model.activate(self.path,hashlib.sha256(raw).hexdigest()):self.fail('invalid bytes armed')
        self.path.unlink()
        with self.assertRaises(Rejected):
            with self.model.activate(self.path,'a'*64):self.fail('missing approval armed')
        target=self.root/'target';target.write_bytes(b'fabricated')
        self.path.symlink_to(target)
        with self.assertRaises(Rejected):
            with self.model.activate(self.path,hashlib.sha256(target.read_bytes()).hexdigest()):self.fail('symlink armed')

    def test_replay_rejected_after_normal_exit_and_new_process_model(self):
        expected=self.write()
        with self.model.activate(self.path,expected):pass
        for model in (self.model,self.make_model()):
            with self.assertRaisesRegex(Rejected,'approval_reused'):
                with model.activate(self.path,expected):self.fail('replay armed')
            self.assertFalse(any(model.gates.values.values()))

    def test_new_approval_id_cannot_reuse_the_trial_identity(self):
        with self.model.activate(self.path,self.write()):pass
        self.approval['approval_id']='c'*64
        with self.assertRaisesRegex(Rejected,'approval_reused'):
            with self.make_model().activate(self.path,self.write()):self.fail('trial recaptured')

    def test_concurrent_replay_has_exactly_one_successful_claim(self):
        expected=self.write()
        def attempt():
            model=self.make_model()
            try:
                with model.activate(self.path,expected):return 'claimed'
            except Rejected:return 'rejected'
            finally:self.assertFalse(any(model.gates.values.values()))
        with ThreadPoolExecutor(max_workers=2) as pool:
            self.assertEqual(sorted(pool.map(lambda _:attempt(),range(2))),['claimed','rejected'])

    def test_interruptions_disarm_and_consume_approval_even_before_capture(self):
        for index,error in enumerate((KeyboardInterrupt(),SystemExit(),RuntimeError('fabricated'))):
            self.approval['approval_id']=hashlib.sha256(str(index).encode()).hexdigest()
            self.approval['state_id']=hashlib.sha256(('trial'+str(index)).encode()).hexdigest()
            model=self.make_model();expected=self.write()
            with self.assertRaises(type(error)):
                with model.activate(self.path,expected):raise error
            self.assertFalse(any(model.gates.values.values()))
            with self.assertRaises(Rejected):
                with self.make_model().activate(self.path,expected):self.fail('interrupted approval reused')

    def test_interrupted_capture_keeps_consumed_capture_marker_and_never_rereads(self):
        expected=self.write();callback=Mock(side_effect=KeyboardInterrupt())
        with self.assertRaises(KeyboardInterrupt):
            with self.model.activate(self.path,expected) as lease:lease.capture(callback)
        callback.assert_called_once()
        self.assertTrue((self.claims/('capture-'+self.approval['state_id'])).is_file())
        with self.assertRaises(Rejected):
            with self.make_model().activate(self.path,expected) as lease:lease.capture(callback)
        callback.assert_called_once()

    def test_second_capture_is_rejected_while_first_lease_still_active(self):
        with self.model.activate(self.path,self.write()) as lease:
            callback=Mock(return_value=[]);lease.capture(callback)
            with self.assertRaisesRegex(Rejected,'approval_reused'):lease.capture(callback)
            callback.assert_called_once()

    def test_expiry_and_monotonic_deadline_disarm_before_any_new_operation(self):
        for index,change in enumerate(('wall','monotonic')):
            self.approval['approval_id']=hashlib.sha256(('id'+str(index)).encode()).hexdigest()
            self.approval['state_id']=hashlib.sha256(('state'+str(index)).encode()).hexdigest()
            self.now=1000;self.elapsed=0;model=self.make_model()
            with model.activate(self.path,self.write()) as lease:
                if change=='wall':self.now=1500
                else:self.elapsed=240;self.now=900  # Backwards wall clock cannot extend work.
                callback=Mock()
                with self.assertRaises(Rejected):lease.capture(callback)
                callback.assert_not_called();self.assertFalse(any(model.gates.values.values()))

    def test_approval_or_code_modification_and_wrong_destination_disarm(self):
        for index,change in enumerate(('approval','code','destination')):
            self.code.write_bytes(b'fabricated-code-only')
            self.approval['approval_id']=hashlib.sha256(('mutation'+str(index)).encode()).hexdigest()
            self.approval['state_id']=hashlib.sha256(('stream'+str(index)).encode()).hexdigest()
            model=self.make_model()
            with model.activate(self.path,self.write()) as lease:
                if change=='approval':self.path.write_text(self.path.read_text()+' ')
                if change=='code':self.code.write_bytes(b'changed fabricated code')
                callback=Mock();destination=dict(DESTINATION,port=8003) if change=='destination' else DESTINATION
                with self.assertRaises(Rejected):lease.deliver(callback,destination)
                callback.assert_not_called();self.assertFalse(any(model.gates.values.values()))

    def test_claim_write_failure_never_arms_and_does_not_unconsume_approval(self):
        expected=self.write()
        with patch('tests.phase3e_activation_model.os.fsync',side_effect=OSError('fabricated disk failure')):
            with self.assertRaisesRegex(Rejected,'claim_failed'):
                with self.model.activate(self.path,expected):self.fail('failed claim armed')
        self.assertFalse(any(self.model.gates.values.values()))
        with self.assertRaises(Rejected):
            with self.make_model().activate(self.path,expected):self.fail('failed claim reused')


if __name__=='__main__':unittest.main()
