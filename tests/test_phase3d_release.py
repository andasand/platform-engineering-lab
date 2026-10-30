"""Release gates and state transitions, using only disposable fabricated state."""
import hashlib
import json
from pathlib import Path
import sqlite3
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from collectors.windows_security import ssm_transport as ssm
from collectors.windows_security import windows_events as win
from collectors.windows_security.collector import Outbox, SyntheticReceiver


def record(number):
    return dict(metadata=dict(provider=win.PROVIDER, channel='Security', event_id=4624,
                              record_id=number, timestamp='2026-10-30T18:00:00.1234567Z', logon_type=2),
                bookmark=f'<BookmarkList><Bookmark Channel="Security" RecordId="{number}"/></BookmarkList>')


class ReleaseStateTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        self.path = Path(self.folder.name) / 'outbox.sqlite3'

    def test_fresh_state_initializes_metadata_policy_without_adopting_a_cursor(self):
        box = win.open_outbox(self.path)
        try:
            self.assertEqual(box.db.execute('SELECT policy FROM settings').fetchall()[0][0], win.POLICY)
            for table in ('outbox', 'checkpoints', 'source_cursors'):
                self.assertEqual(box.db.execute(f'SELECT count(*) FROM {table}').fetchone()[0], 0)
            self.assertEqual(win.stage_metadata_batch(box, [], 'fake-host', 'fake-gen'), 0)
        finally:
            box.close()
        box = win.open_outbox(self.path)
        box.close()

    def test_legacy_minimal_policy_rejection_does_not_add_tables_or_change_bytes(self):
        for index, policy in enumerate(('windows-security-3b-real-v1', 'windows-security-3b-synthetic-v1', 'synthetic-security-v2')):
            path = self.path.with_name(f'legacy-{index}.sqlite3')
            with sqlite3.connect(path) as db:
                db.execute('CREATE TABLE settings(policy TEXT NOT NULL)')
                db.execute('INSERT INTO settings VALUES (?)', (policy,))
            before = path.read_bytes()
            names = set(path.parent.iterdir())
            with self.assertRaisesRegex(ValueError, 'Policy changed'):
                win.open_outbox(path)
            self.assertEqual(path.read_bytes(), before)
            self.assertEqual(set(path.parent.iterdir()), names)

    def test_legacy_cursor_queue_receipts_and_binding_are_untouched_on_rejection(self):
        legacy = Outbox(self.path, policy='windows-security-3b-synthetic-v1')
        try:
            with legacy.db:
                legacy.db.execute('INSERT INTO checkpoints VALUES (?,?)', ('fabricated-stream', 123))
                legacy.db.execute('INSERT INTO source_cursors VALUES (?,?,?,?)',
                                  ('fabricated-stream', 123, record(123)['bookmark'], hashlib.sha256(b'<Event>fabricated</Event>').hexdigest()))
                for number, state in enumerate(('pending', 'sending', 'acked', 'unknown', 'blocked')):
                    legacy.db.execute('INSERT INTO outbox(event_key,payload,state,attempts,next_at,receipt,reason) VALUES (?,?,?,?,?,?,?)',
                                      (str(number), '{}', state, 2, 10, 7 if state == 'acked' else None, 'fabricated'))
                legacy.db.execute('CREATE TABLE delivery_binding(destination TEXT NOT NULL)')
                legacy.db.execute('INSERT INTO delivery_binding VALUES (?)', ('offline:synthetic-receiver',))
        finally:
            legacy.close()
        before = self.path.read_bytes()
        with self.assertRaises(ValueError): win.open_outbox(self.path)
        self.assertEqual(self.path.read_bytes(), before)

    def test_unversioned_or_empty_policy_history_cannot_be_silently_adopted(self):
        for name, settings in (('missing', False), ('empty', True)):
            path = self.path.with_name(name + '.sqlite3')
            with sqlite3.connect(path) as db:
                db.execute('CREATE TABLE checkpoints(stream TEXT, record_id INTEGER)')
                db.execute('INSERT INTO checkpoints VALUES (?,?)', ('synthetic', 123))
                if settings:
                    db.execute('CREATE TABLE settings(policy TEXT NOT NULL)')
            before = path.read_bytes()
            with self.assertRaises(ValueError): win.open_outbox(path)
            self.assertEqual(path.read_bytes(), before)

    def test_restart_recovers_inflight_delivery_without_moving_metadata_cursor(self):
        box = win.open_outbox(self.path)
        receiver = SyntheticReceiver(Path(self.folder.name) / 'receiver.sqlite3')
        self.addCleanup(receiver.close)
        try:
            self.assertEqual(win.stage_metadata_batch(box, [record(123)], 'fake-host', 'fake-gen'), 1)
            cursor = tuple(box.db.execute('SELECT * FROM source_cursors').fetchone())
            payload = json.loads(box.db.execute('SELECT payload FROM outbox').fetchone()[0])
            original_reply = receiver(payload)  # Committed before the simulated crash.
            with box.db:
                box.db.execute("UPDATE outbox SET state='sending',attempts=1")
        finally:
            box.close()
        box = win.open_outbox(self.path)
        try:
            self.assertEqual(box.summary(), {'unknown': 1})
            self.assertEqual(tuple(box.db.execute('SELECT * FROM source_cursors').fetchone()), cursor)
            self.assertEqual(win.stage_metadata_batch(box, [record(123)], 'fake-host', 'fake-gen'), 0)
            self.assertEqual(box.flush(receiver), 1)
            self.assertEqual(box.db.execute('SELECT receipt FROM outbox').fetchone()[0], original_reply['event_id'])
            self.assertEqual(receiver.db.execute('SELECT count(*) FROM received').fetchone()[0], 1)
        finally:
            box.close()

    def test_fresh_native_resume_and_inconsistent_checkpoints_fail_before_subprocess(self):
        with patch.object(win, 'REAL_COLLECTION_APPROVED', True), patch.object(win.subprocess, 'run') as execute:
            box = win.open_outbox(self.path, synthetic=False)
            try:
                source = win.WindowsEventSource.__new__(win.WindowsEventSource)
                source.host_alias, source.generation, source.start = 'fake-host', 'fake-gen', 'resume'
                with self.assertRaisesRegex(ValueError, 'No bookmark'): source.capture(box)
                stream = json.dumps(['fake-host', 'fake-gen', 'Security'], separators=(',', ':'))
                with box.db:
                    box.db.execute('INSERT INTO checkpoints VALUES (?,?)', (stream, 123))
                for start in ('oldest', 'resume'):
                    source.start = start
                    with self.assertRaisesRegex(ValueError, 'require reconciliation'): source.capture(box)
                execute.assert_not_called()
            finally:
                box.close()


class ReleaseGateTests(unittest.TestCase):
    def test_real_source_and_aws_gates_are_disabled(self):
        self.assertIs(win.REAL_COLLECTION_APPROVED, False)
        self.assertIs(ssm.AWS_TRANSMISSION_APPROVED, False)
        native = Path(win.__file__).with_name('read_security_events.ps1').read_text()
        self.assertIn('$Phase3BRealCollectionApproved = $false', native)
        with patch.object(win.subprocess, 'run') as execute:
            with self.assertRaises(PermissionError): win.WindowsEventSource('fake-host', 'fake-gen')
            execute.assert_not_called()

    def test_disabled_aws_gate_blocks_credentials_sessions_and_synthetic_delivery(self):
        with patch.object(ssm.subprocess, 'run') as execute, patch.object(ssm.subprocess, 'Popen') as start, patch.object(ssm.shutil, 'which') as find, patch.object(ssm.socket, 'socket') as socket:
            tunnel = ssm.SsmTunnel()
            with self.assertRaises(PermissionError): tunnel.__enter__()
            with self.assertRaises(PermissionError): tunnel._aws('sts', 'get-caller-identity')
            sender = ssm.SsmSender(tunnel)
            with patch.object(sender.http, 'request') as send:
                with self.assertRaises(PermissionError): sender.idempotency_ready()
                with self.assertRaises(PermissionError): sender({'message': 'Synthetic Windows Security event 4624'})
                send.assert_not_called()
            execute.assert_not_called(); start.assert_not_called(); find.assert_not_called(); socket.assert_not_called()


if __name__ == '__main__':
    unittest.main()
