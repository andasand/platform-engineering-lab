"""Fabricated metadata only: no native process, Windows events or AWS access."""
import copy
import json
from pathlib import Path
import sqlite3
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from collectors.windows_security import windows_events as win
from collectors.windows_security.collector import SyntheticReceiver


def fabricated(record=123, event_id=4624, logon=2):
    metadata = dict(channel='Security', provider=win.PROVIDER, event_id=event_id,
                    record_id=record, timestamp='2026-10-30T18:00:00.1234567Z')
    if event_id != 4688:
        metadata['logon_type'] = logon
    return dict(metadata=metadata, bookmark=f'<BookmarkList><Bookmark Channel="Security" RecordId="{record}" IsCurrent="true"/></BookmarkList>')


class MetadataIntegrationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.path = Path(self.temp.name) / 'outbox.sqlite3'
        self.box = win.open_outbox(self.path)
        self.addCleanup(lambda: self.box.close())

    def stage(self, records):
        return win.stage_metadata_batch(self.box, records, 'fabricated-host', 'generation-one')

    def test_metadata_filtering_redaction_and_native_precision(self):
        rows = [fabricated(1), fabricated(2, 4625, None), fabricated(3, 4688), fabricated(4, logon=3)]
        self.assertEqual(self.stage(rows), 3)
        payloads = [json.loads(row[0]) for row in self.box.db.execute('SELECT payload FROM outbox')]
        self.assertTrue(all(p['timestamp'] == '2026-10-30T18:00:00.123456Z' for p in payloads))
        self.assertTrue(all(p['username'] is None and p['source_ip'] is None for p in payloads))
        cursor = dict(self.box.db.execute('SELECT * FROM source_cursors').fetchone())
        self.assertEqual(cursor['record_id'], 4)  # Filtered logon advances capture.
        self.assertEqual(cursor['anchor_hash'], win.metadata_anchor(rows[-1]['metadata']))
        self.assertNotEqual(win.metadata_anchor(rows[-1]['metadata']), win.metadata_anchor(dict(rows[-1]['metadata'], timestamp='2026-10-30T18:00:00.1234568Z')))

    def test_changed_bookmark_format_does_not_change_identity(self):
        row = fabricated()
        self.stage([row])
        before = self.box.db.execute('SELECT event_key FROM outbox').fetchone()[0]
        row['bookmark'] = '<BookmarkList>\n<Bookmark RecordId="123" Channel="Security"/>\n</BookmarkList>'
        self.assertEqual(self.stage([row]), 0)
        self.assertEqual(self.box.db.execute('SELECT event_key FROM outbox').fetchone()[0], before)

    def test_malformed_metadata_is_atomic_and_does_not_persist_canaries(self):
        mutations = [lambda r: r['metadata'].update(username='SECRET_CANARY'),
                     lambda r: r.update(xml='SECRET_CANARY'),
                     lambda r: r['metadata'].update(timestamp='SECRET_CANARY'),
                     lambda r: r['metadata'].update(record_id=True),
                     lambda r: r.update(bookmark='<!DOCTYPE x><BookmarkList/>'),
                     lambda r: r.update(bookmark='<BookmarkList><Bookmark Channel="Security" RecordId="999"/></BookmarkList>')]
        for change in mutations:
            row = fabricated(2)
            change(row)
            with self.assertRaises((ValueError, win.ET.ParseError)):
                self.stage([fabricated(1), row])
            self.assertEqual(self.box.summary(), {})
            self.assertEqual(self.box.db.execute('SELECT count(*) FROM checkpoints').fetchone()[0], 0)
            self.assertNotIn(b'SECRET_CANARY', self.path.read_bytes())

    def test_out_of_order_duplicate_or_oversized_batch_rolls_back(self):
        for rows in ([fabricated(2), fabricated(1)], [fabricated(1), fabricated(1)], [fabricated(n) for n in range(1,102)]):
            with self.assertRaises(ValueError): self.stage(rows)
            self.assertEqual(self.box.summary(), {})

    def test_restart_lost_ack_and_cursor_replay(self):
        self.stage([fabricated()])
        receiver = SyntheticReceiver(Path(self.temp.name) / 'receiver.sqlite3', failure='after-commit')
        self.addCleanup(receiver.close)
        self.assertEqual(self.box.flush(receiver, clock=lambda: 10), 0)
        cursor = dict(self.box.db.execute('SELECT * FROM source_cursors').fetchone())
        self.box.close()
        self.box = win.open_outbox(self.path)
        self.assertEqual(self.stage([fabricated()]), 0)
        self.assertEqual(dict(self.box.db.execute('SELECT * FROM source_cursors').fetchone()), cursor)
        self.assertEqual(self.box.flush(receiver, clock=lambda: 11), 1)
        self.assertEqual(receiver.db.execute('SELECT count(*) FROM received').fetchone()[0], 1)

    def test_full_xml_real_path_stays_disabled_even_with_metadata_gate_override(self):
        with patch.object(win, 'REAL_COLLECTION_APPROVED', True):
            with self.assertRaises(PermissionError): win.stage_xml_batch(self.box, [], 'host', 'gen', synthetic=False)
            with self.assertRaises(PermissionError): win.parse_event_xml('<Event/>', 'host', 'gen', synthetic=False)

    def test_legacy_policy_is_rejected_without_changing_existing_state(self):
        legacy = Path(self.temp.name) / 'legacy.sqlite3'
        with sqlite3.connect(legacy) as db:
            db.execute('CREATE TABLE settings(policy TEXT NOT NULL)')
            db.execute('INSERT INTO settings VALUES (?)', ('windows-security-3b-real-v1',))
        with patch.object(win, 'REAL_COLLECTION_APPROVED', True):
            with self.assertRaises(ValueError): win.open_outbox(legacy, synthetic=False)
        with sqlite3.connect(legacy) as db:
            self.assertEqual(db.execute('SELECT policy FROM settings').fetchone()[0], 'windows-security-3b-real-v1')

    def test_resume_bridge_receives_metadata_anchor_and_native_cursor(self):
        # Enable only a scoped test override with a mocked subprocess boundary.
        with patch.object(win, 'REAL_COLLECTION_APPROVED', True), patch.dict(win.os.environ, {'SystemRoot': 'C:\\Windows'}), patch.object(win.subprocess, 'run') as execute:
            box = win.open_outbox(Path(self.temp.name) / 'fake-native.sqlite3', synthetic=False)
            self.addCleanup(box.close)
            source = win.WindowsEventSource.__new__(win.WindowsEventSource)
            source.host_alias, source.generation, source.start = 'fake-host', 'fake-gen', 'oldest'
            execute.return_value = SimpleNamespace(returncode=0, stdout=json.dumps([fabricated()]))
            self.assertEqual(source.capture(box, limit=1), 1)
            source.start = 'resume'
            execute.return_value = SimpleNamespace(returncode=0, stdout='[]')
            self.assertEqual(source.capture(box, limit=1), 0)
            config = json.loads(execute.call_args.kwargs['input'])
            self.assertEqual(config['anchor_version'], win.ANCHOR_VERSION)
            self.assertEqual(config['cursor']['anchor_hash'], win.metadata_anchor(fabricated()['metadata']))
            self.assertEqual(config['cursor']['record_id'], 123)

    def test_native_output_contract_over_limit_or_bad_data_never_advances_cursor(self):
        with patch.object(win, 'REAL_COLLECTION_APPROVED', True), patch.dict(win.os.environ, {'SystemRoot': 'C:\\Windows'}), patch.object(win.subprocess, 'run') as execute:
            box = win.open_outbox(Path(self.temp.name) / 'bad-native.sqlite3', synthetic=False)
            self.addCleanup(box.close)
            source = win.WindowsEventSource.__new__(win.WindowsEventSource)
            source.host_alias, source.generation, source.start = 'fake-host', 'fake-gen', 'oldest'
            invalid = fabricated(); invalid['metadata'].pop('logon_type')
            process_row = fabricated(event_id=4688); process_row['metadata']['logon_type'] = 2
            for output in ('SECRET_CANARY', '{}', json.dumps([fabricated(1), fabricated(2)]), json.dumps([invalid]), json.dumps([process_row])):
                execute.return_value = SimpleNamespace(returncode=0, stdout=output)
                with self.assertRaisesRegex(ValueError, '^Windows reader returned invalid metadata; details suppressed$'):
                    source.capture(box, limit=1)
                self.assertEqual(box.summary(), {})
                self.assertEqual(box.db.execute('SELECT count(*) FROM source_cursors').fetchone()[0], 0)


if __name__ == '__main__':
    unittest.main()
