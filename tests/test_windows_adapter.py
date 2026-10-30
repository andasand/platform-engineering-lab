import copy
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from collectors.windows_security import windows_events as win
from collectors.windows_security.collector import SyntheticReceiver
from collectors.windows_security.phase3b import bind_delivery, load_synthetic_fixture
from collectors.windows_security.ssm_transport import SsmSender, SsmTunnel, validate_listeners


FIXTURE = Path(__file__).resolve().parents[1] / 'collectors/windows_security/fixtures/phase3b.json'


class WindowsAdapterTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.path = Path(self.temp.name) / 'outbox.sqlite3'
        self.outbox = win.open_outbox(self.path)
        self.addCleanup(lambda: self.outbox.close())
        self.fixture = load_synthetic_fixture(FIXTURE)

    def stage(self, fixture=None):
        fixture = fixture or self.fixture
        return win.stage_xml_batch(self.outbox, fixture['records'], fixture['host_alias'], fixture['generation'])

    def test_selected_ids_and_redaction_before_persistence(self):
        self.assertEqual(self.stage(), 3)
        payloads = [json.loads(row[0]) for row in self.outbox.db.execute('SELECT payload FROM outbox')]
        self.assertEqual([p['event_type'] for p in payloads], ['windows.logon_success', 'windows.logon_failure', 'windows.process_created'])
        self.assertTrue(all(p['source_ip'] is None and p['username'] is None for p in payloads))
        self.assertTrue(all(p['timestamp'].endswith('.123456Z') for p in payloads))
        for path in Path(self.temp.name).iterdir():
            content = path.read_bytes()
            for secret in (b'DO-NOT-PERSIST', b'SYNTHETIC-PRIVATE', b'192.0.2.55', b'private.exe', b'<Event '):
                self.assertNotIn(secret, content)

    def test_native_bookmark_and_outbox_share_transaction(self):
        original = self.outbox.db.execute('SELECT count(*) FROM source_cursors').fetchone()[0]
        with self.assertRaises(ValueError):
            events = [win.parse_event_xml(row['xml'], self.fixture['host_alias'], self.fixture['generation']) for row in self.fixture['records']]
            last = events[-1]
            stream = win.normalize_security_event(last)[0]
            self.outbox.stage(events, max_pending=1, cursor=dict(stream=stream, record_id=last['record_id'],
                bookmark=self.fixture['records'][-1]['bookmark'], anchor_hash='a' * 64))
        self.assertEqual(self.outbox.summary(), {})
        self.assertEqual(self.outbox.db.execute('SELECT count(*) FROM source_cursors').fetchone()[0], original)
        self.assertEqual(self.outbox.db.execute('SELECT count(*) FROM checkpoints').fetchone()[0], 0)

    def test_restart_and_replay_preserve_bookmark_and_ids(self):
        self.stage()
        before = dict(self.outbox.db.execute('SELECT * FROM source_cursors').fetchone())
        ids = [row[0] for row in self.outbox.db.execute('SELECT event_key FROM outbox ORDER BY rowid')]
        self.outbox.close()
        self.outbox = win.open_outbox(self.path)
        self.assertEqual(self.stage(), 0)
        self.assertEqual(dict(self.outbox.db.execute('SELECT * FROM source_cursors').fetchone()), before)
        self.assertEqual([row[0] for row in self.outbox.db.execute('SELECT event_key FROM outbox ORDER BY rowid')], ids)

    def test_older_batch_never_moves_native_cursor_backwards(self):
        self.stage()
        fixture = copy.deepcopy(self.fixture)
        fixture['records'] = fixture['records'][:2]
        self.assertEqual(self.stage(fixture), 0)
        self.assertEqual(self.outbox.db.execute('SELECT record_id FROM source_cursors').fetchone()[0], 6)

    def test_malformed_or_mismatched_bookmark_does_not_stage(self):
        fixture = copy.deepcopy(self.fixture)
        fixture['records'][-1]['bookmark'] = '<BookmarkList><Bookmark Channel="Security" RecordId="999"/></BookmarkList>'
        with self.assertRaises(ValueError): self.stage(fixture)
        self.assertEqual(self.outbox.summary(), {})

    def test_xml_entities_and_wrong_roots_are_rejected(self):
        for xml in ('<!DOCTYPE x [<!ENTITY a "secret">]><Event/>', '<NotAnEvent/>'):
            with self.assertRaises(ValueError):
                win.parse_event_xml(xml, self.fixture['host_alias'], self.fixture['generation'])

    def test_real_source_is_blocked_before_any_process_or_log_access(self):
        with patch.object(win.subprocess, 'run') as execute:
            with self.assertRaises(PermissionError): win.WindowsEventSource('workstation-a', 'generation-a')
            with self.assertRaises(PermissionError):
                win.parse_event_xml(self.fixture['records'][0]['xml'], 'workstation-a', 'generation-a', synthetic=False)
            execute.assert_not_called()

    def test_lost_ack_restart_retries_to_original_id(self):
        self.stage()
        receiver = SyntheticReceiver(Path(self.temp.name) / 'receiver.sqlite3', failure='after-commit')
        self.addCleanup(receiver.close)
        self.assertEqual(self.outbox.flush(receiver, clock=lambda: 10), 0)
        self.outbox.close()
        self.outbox = win.open_outbox(self.path)
        self.assertEqual(self.stage(), 0)
        self.assertEqual(self.outbox.flush(receiver, clock=lambda: 11), 3)
        self.assertEqual(self.outbox.db.execute('SELECT receipt FROM outbox WHERE rowid=1').fetchone()[0], 1)
        self.assertEqual(receiver.db.execute('SELECT count(*) FROM received').fetchone()[0], 3)

    def test_native_bridge_orchestration_with_fabricated_output_only(self):
        # The policy override and process output are confined to this unit test.
        # No PowerShell process, Windows API, or network call can execute here.
        from types import SimpleNamespace
        records = []
        for row in self.fixture['records'][:4]:
            metadata = win.parse_event_xml(row['xml'], self.fixture['host_alias'], self.fixture['generation'])
            for key in ('synthetic', 'host_alias', 'generation'):
                metadata.pop(key)
            records.append(dict(metadata=metadata, bookmark=row['bookmark']))
        with patch.object(win, 'REAL_COLLECTION_APPROVED', True), \
             patch.dict(win.os.environ, {'SystemRoot': 'C:\\Windows'}), \
             patch.object(win.subprocess, 'run', return_value=SimpleNamespace(returncode=0, stdout=json.dumps(records))) as bridge:
            real_box = win.open_outbox(Path(self.temp.name) / 'fabricated-native.sqlite3', synthetic=False)
            try:
                source = win.WindowsEventSource.__new__(win.WindowsEventSource)
                source.host_alias = self.fixture['host_alias']
                source.generation = self.fixture['generation']
                source.start = 'oldest'
                self.assertEqual(source.capture(real_box), 3)
                self.assertEqual(bridge.call_args.kwargs['encoding'], 'utf-8')
                self.assertEqual(real_box.db.execute('SELECT record_id FROM source_cursors').fetchone()[0], 4)
            finally:
                real_box.close()

    def test_source_mode_cannot_share_synthetic_policy(self):
        event = win.parse_event_xml(self.fixture['records'][0]['xml'], self.fixture['host_alias'], self.fixture['generation'])
        event['synthetic'] = False
        with self.assertRaises(ValueError): self.outbox.stage([event])
        self.assertEqual(self.outbox.summary(), {})

    def test_offline_acks_cannot_be_reused_as_aws_acks(self):
        bind_delivery(self.outbox, 'offline')
        self.stage()
        bind_delivery(self.outbox, 'offline')
        with self.assertRaises(ValueError): bind_delivery(self.outbox, 'ssm')

    def test_unbound_history_is_not_silently_assigned_a_destination(self):
        self.stage()
        with self.assertRaises(ValueError): bind_delivery(self.outbox, 'ssm')


class TunnelSafetyTests(unittest.TestCase):
    def test_only_owned_loopback_listeners_are_accepted(self):
        validate_listeners([dict(address='127.0.0.1', owned=True), dict(address='::1', owned=True)])
        for rows in ([], [dict(address='0.0.0.0', owned=True)], [dict(address='::', owned=True)],
                     [dict(address='127.0.0.1', owned=False)]):
            with self.assertRaises(RuntimeError): validate_listeners(rows)

    def test_dead_tunnel_has_no_direct_fallback(self):
        tunnel = SsmTunnel()
        with self.assertRaises(RuntimeError): tunnel.assert_alive()

    def test_wrong_account_does_not_start_session(self):
        tunnel = SsmTunnel()
        with patch('collectors.windows_security.ssm_transport.AWS_TRANSMISSION_APPROVED', True), \
             patch('collectors.windows_security.ssm_transport.shutil.which', return_value='/synthetic/tool'), \
             patch.object(tunnel, '_aws', return_value={'Account': '000000000000'}), \
             patch('collectors.windows_security.ssm_transport.subprocess.Popen') as start:
            with self.assertRaises(RuntimeError): tunnel.__enter__()
            start.assert_not_called()

    def test_real_payload_is_blocked_before_http(self):
        sender = SsmSender(SsmTunnel())
        with patch.object(sender.http, '__call__') as send:
            from collectors.windows_security.collector import PermanentRejection
            with self.assertRaises(PermanentRejection): sender({'message': 'Windows Security event 4688'})
            send.assert_not_called()


if __name__ == '__main__':
    unittest.main()
