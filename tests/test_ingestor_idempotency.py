"""Synthetic integration tests against an explicitly selected disposable database.

PHASE3_TEST_DSN must name phase3_synthetic_test on a non-default loopback port.
Tests never connect to the repository's .env database or AWS.
"""

import asyncio
from concurrent.futures import ThreadPoolExecutor
import importlib.util
import json
import os
from pathlib import Path
import socket
import tempfile
import threading
import time
import unittest
from unittest.mock import patch
import uuid

import psycopg
from psycopg.conninfo import conninfo_to_dict
from fastapi.testclient import TestClient
import uvicorn

verification_spec = importlib.util.spec_from_file_location('phase3_verification', Path(__file__).resolve().parents[1] / 'scripts/verify_phase3.py')
verification = importlib.util.module_from_spec(verification_spec)
verification_spec.loader.exec_module(verification)

from collectors.windows_security.collector import Outbox, normalize
from collectors.windows_security.local_transport import LocalHttpSender


ROOT = Path(__file__).resolve().parents[1]
DSN = os.getenv('PHASE3_TEST_DSN')


@unittest.skipUnless(DSN, 'Set PHASE3_TEST_DSN to an isolated synthetic PostgreSQL database')
class IngestorIntegrationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        options = conninfo_to_dict(DSN)
        if options.get('dbname') != 'phase3_synthetic_test' or options.get('host') != '127.0.0.1' or options.get('port', '5432') == '5432':
            raise ValueError('Refusing a database other than the disposable non-default loopback test instance')
        cls.migration = (ROOT / 'database/migrations/002_source_event_id.sql').read_text()
        with psycopg.connect(DSN, autocommit=True) as conn:
            conn.execute((ROOT / 'database/init/001_security_events.sql').read_text())
            # Model a pre-migration event. Existing rows must survive unchanged.
            cls.legacy_id = conn.execute(
                "INSERT INTO security_events(event_time,service,event_type,severity,message,raw_event) "
                "VALUES ('2026-10-30T00:00:00Z','synthetic-legacy','test','INFO','preserve me','{}') RETURNING id"
            ).fetchone()[0]
            cls.legacy_before = conn.execute(
                'SELECT id,event_time,service,event_type,severity,source_ip,username,message,raw_event,created_at '
                'FROM security_events WHERE id=%s', (cls.legacy_id,)).fetchone()
            conn.execute(cls.migration)
        spec = importlib.util.spec_from_file_location('phase3_ingestor', ROOT / 'services/log-ingestor/main.py')
        cls.module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.module)
        cls.fixture = json.loads((ROOT / 'collectors/windows_security/fixtures/security.json').read_text())

    def setUp(self):
        def connect():
            conn = psycopg.connect(DSN)
            conn.isolation_level = psycopg.IsolationLevel.READ_COMMITTED
            return conn
        self.connection_patch = patch.object(self.module, 'get_connection', connect)
        self.connection_patch.start()
        self.addCleanup(self.connection_patch.stop)
        self.client = TestClient(self.module.app)
        self.addCleanup(self.client.close)
        self.payload = normalize(dict(self.fixture[0], generation='test-' + uuid.uuid4().hex))[3]

    def count(self, source_id):
        with psycopg.connect(DSN) as conn:
            return conn.execute('SELECT count(*) FROM security_events WHERE source_event_id=%s', (source_id,)).fetchone()[0]

    def test_migration_repeatable_and_preserves_legacy_rows(self):
        with psycopg.connect(DSN, autocommit=True) as conn:
            conn.execute(self.migration)
            after = conn.execute('SELECT * FROM security_events WHERE id=%s', (self.legacy_id,)).fetchone()
            self.assertEqual(after[:-1], self.legacy_before)
            self.assertIsNone(after[-1])

    def test_duplicate_submissions_return_original_record(self):
        first = self.client.post('/events', json=self.payload)
        self.assertEqual(first.status_code, 200)
        with psycopg.connect(DSN) as conn:
            before = conn.execute('SELECT * FROM security_events WHERE id=%s', (first.json()['event_id'],)).fetchone()
        second = self.client.post('/events', json=self.payload)
        self.assertEqual(second.status_code, 200)
        self.assertEqual(first.json(), second.json())
        self.assertEqual(self.count(self.payload['source_event_id']), 1)
        with psycopg.connect(DSN) as conn:
            self.assertEqual(before, conn.execute('SELECT * FROM security_events WHERE id=%s', (first.json()['event_id'],)).fetchone())

    def test_simultaneous_duplicates_return_one_id(self):
        def submit(_):
            with TestClient(self.module.app) as client:
                response = client.post('/events', json=self.payload)
                self.assertEqual(response.status_code, 200, response.text)
                return response.json()['event_id']
        with ThreadPoolExecutor(max_workers=8) as pool:
            ids = list(pool.map(submit, range(16)))
        self.assertEqual(len(set(ids)), 1)
        self.assertEqual(self.count(self.payload['source_event_id']), 1)

    def test_conflicting_payload_returns_409_without_replacing_original(self):
        first = self.client.post('/events', json=self.payload).json()
        response = self.client.post('/events', json=dict(self.payload, message='changed synthetic payload'))
        self.assertEqual(response.status_code, 409)
        self.assertEqual(self.client.post('/events', json=self.payload).json(), first)
        self.assertEqual(self.count(self.payload['source_event_id']), 1)

    def test_unique_constraint_enforced_outside_api(self):
        self.client.post('/events', json=self.payload)
        with self.assertRaises(psycopg.errors.UniqueViolation):
            with psycopg.connect(DSN) as conn:
                conn.execute(
                    "INSERT INTO security_events(event_time,service,event_type,severity,message,raw_event,source_event_id) "
                    "VALUES (now(),'synthetic','test','INFO','test','{}',%s)", (self.payload['source_event_id'],))

    def test_legacy_clients_keep_response_shape_and_distinct_insertions(self):
        self.payload.pop('source_event_id')
        first = self.client.post('/events', json=self.payload)
        second = self.client.post('/events', json=self.payload)
        self.assertEqual(first.status_code, 200)
        self.assertNotEqual(first.json()['event_id'], second.json()['event_id'])
        self.assertEqual(set(first.json()), {'status', 'event_id', 'service', 'event_type', 'severity'})

    def test_timestamp_and_severity_canonicalization(self):
        first = self.client.post('/events', json=self.payload)
        equivalent = dict(self.payload, timestamp='2026-10-30T09:00:00-04:00', severity='info')
        self.assertEqual(self.client.post('/events', json=equivalent).json(), first.json())

    def test_identifier_validation(self):
        for bad in ('', 'spaces are invalid', 'x' * 129, 123):
            self.assertEqual(self.client.post('/events', json=dict(self.payload, source_event_id=bad)).status_code, 422)

    def test_ready_advertises_idempotency(self):
        self.assertEqual(self.client.get('/ready').json()['capabilities'], {'source_event_id': 'v1'})

    def test_missing_constraint_fails_readiness(self):
        # Transaction rollback preserves the isolated schema, including the index.
        with psycopg.connect(DSN) as conn:
            conn.execute('ALTER TABLE security_events DROP CONSTRAINT security_events_source_event_id_key')
            # Readiness uses another connection, so test via the same transaction.
            class BorrowedConnection:
                def __enter__(self):
                    return conn

                def __exit__(self, *args):
                    pass
            with patch.object(self.module, 'get_connection', BorrowedConnection):
                self.assertEqual(self.client.get('/ready').status_code, 503)
            conn.rollback()

    def test_real_http_timeout_after_commit_and_collector_restart(self):
        committed = threading.Event()
        app = self.module.app

        class LoseFirstResponse:
            lost = False

            async def __call__(self, scope, receive, send):
                if scope['type'] == 'http' and scope['path'] == '/events' and not self.lost:
                    self.lost = True
                    messages = []

                    async def capture(message):
                        messages.append(message)
                    await app(scope, receive, capture)
                    committed.set()  # FastAPI handler has committed to PostgreSQL.
                    await asyncio.sleep(1.5)  # Longer than the actual HTTP timeout.
                    for message in messages:
                        await send(message)
                else:
                    await app(scope, receive, send)

        sock = socket.socket()
        sock.bind(('127.0.0.1', 0))
        server = uvicorn.Server(uvicorn.Config(LoseFirstResponse(), log_level='error', lifespan='off'))
        thread = threading.Thread(target=server.run, kwargs={'sockets': [sock]}, daemon=True)
        thread.start()
        try:
            deadline = time.monotonic() + 5
            while not server.started and time.monotonic() < deadline:
                time.sleep(0.01)
            self.assertTrue(server.started)
            sender = LocalHttpSender(sock.getsockname()[1], timeout=1)
            with tempfile.TemporaryDirectory() as directory:
                path = Path(directory) / 'outbox.sqlite3'
                outbox = Outbox(path)
                self.addCleanup(outbox.close)
                event = dict(self.fixture[0], generation='timeout-' + uuid.uuid4().hex)
                payload = normalize(event)[3]
                outbox.stage([event])
                self.assertEqual(outbox.flush(sender, clock=lambda: 10), 0)
                self.assertTrue(committed.wait(2))
                self.assertEqual(outbox.summary(), {'pending': 1})
                self.assertEqual(self.count(payload['source_event_id']), 1)
                with psycopg.connect(DSN) as conn:
                    original_id = conn.execute('SELECT id FROM security_events WHERE source_event_id=%s', (payload['source_event_id'],)).fetchone()[0]
                outbox.close()
                outbox = Outbox(path)
                try:
                    self.assertEqual(outbox.stage([event]), 0)
                    self.assertEqual(outbox.flush(sender, clock=lambda: 11), 1)
                    self.assertEqual(outbox.db.execute('SELECT receipt FROM outbox').fetchone()[0], original_id)
                    self.assertEqual(self.count(payload['source_event_id']), 1)
                finally:
                    outbox.close()
        finally:
            server.should_exit = True
            thread.join(5)
            sock.close()

    def test_retry_baseline_with_preapplied_migration_and_four_records(self):
        # This connection targets only the guarded disposable test database.
        # The transaction restores its prior rows/sequence on exit; no application
        # or AWS database is used by the local test runner.
        with psycopg.connect(DSN) as conn:
            try:
                conn.execute('TRUNCATE public.security_events RESTART IDENTITY')
                conn.execute("SET TIME ZONE 'UTC'")
                for _ in range(2):
                    conn.execute("INSERT INTO security_events(event_time,service,event_type,severity,message,raw_event) VALUES (now(),'synthetic-original','test','INFO','synthetic','{}')")
                class BorrowedConnection:
                    def __enter__(self): return conn
                    def __exit__(self, *args): pass
                with patch.object(self.module, 'get_connection', BorrowedConnection):
                    def send(path, payload=None, expected=200):
                        response = self.client.get(path) if payload is None else self.client.post(path, json=payload)
                        self.assertEqual(response.status_code, expected)
                        return response.json()
                    event = verification.existing_event()
                    self.assertEqual(send('/events', event)['event_id'], 3)
                    self.assertEqual(send('/events', event)['event_id'], 3)
                    send('/events', dict(event, message='Synthetic conflicting content'), 409)
                    legacy = dict(event)
                    legacy.pop('source_event_id')
                    send('/events', legacy)
                    baseline = conn.execute(verification.SNAPSHOT_SQL).fetchone()[0]
                    verification.validate_baseline(baseline)
                    self.assertEqual([row['id'] for row in baseline['records']], [1, 2, 3, 6])
                    self.assertEqual(verification.acceptance(send)['event_id'], 3)
                    after = conn.execute(verification.SNAPSHOT_SQL).fetchone()[0]
                    verification.compare_baseline(baseline, after)
                    self.assertEqual(after['rows'], 4)
                    self.assertGreater(after['sequence'], baseline['sequence'])
            finally:
                conn.rollback()

    def test_phase3b_synthetic_xml_contract_and_replay(self):
        from collectors.windows_security.windows_events import parse_event_xml, normalize_security_event
        fixture = json.loads((ROOT / 'collectors/windows_security/fixtures/phase3b.json').read_text())
        generation = 'api-test-' + uuid.uuid4().hex
        accepted = []
        for row in fixture['records']:
            event = parse_event_xml(row['xml'], fixture['host_alias'], generation)
            payload = normalize_security_event(event)[3]
            if payload is None:
                continue
            first = self.client.post('/events', json=payload)
            second = self.client.post('/events', json=payload)
            self.assertEqual(first.status_code, 200)
            self.assertEqual(first.json(), second.json())
            self.assertEqual(self.count(payload['source_event_id']), 1)
            self.assertNotIn('DO-NOT-PERSIST', json.dumps(payload))
            self.assertIsNone(payload['username'])
            self.assertIsNone(payload['source_ip'])
            accepted.append(payload['event_type'])
        self.assertEqual(accepted, ['windows.logon_success', 'windows.logon_failure', 'windows.process_created'])

    def test_phase3e_one_shot_metadata_to_postgres_and_remote_verifier(self):
        # Production verifier SQL/normalization against the guarded disposable DB;
        # all Windows, AWS, service-inspect and Prometheus boundaries are fakes.
        import io
        from types import SimpleNamespace
        from collectors.windows_security import phase3e, phase3e_live, phase3e_remote
        client = self.client
        def fake_command(argv):
            if any(value.startswith('exec psql') for value in argv):
                with psycopg.connect(DSN, autocommit=True) as conn:
                    with conn.cursor() as cur:
                        cur.execute(argv[-1], prepare=False)
                        result = None
                        while True:
                            if cur.description is not None:
                                result = json.dumps(cur.fetchone()[0])
                            if not cur.nextset():
                                break
                        return result
            if argv[:3] == ['git','-C',str(ROOT)]:
                return phase3e_live.REVISION
            if argv[0:2] == ['docker','inspect']:
                return '|'.join(json.dumps(v) for v in ['a'*64,'b'*64,'running','healthy','2026-10-30T00:00:00Z',0,[]])
            if argv[-3:-1] == ['ps','-q']:
                return 'a'*64
            raise AssertionError('Unexpected synthetic verifier command')
        def open_metrics(url, timeout):
            self.assertEqual(url,'http://127.0.0.1:9090/api/v1/targets?state=active')
            return io.BytesIO(json.dumps({'data': {'activeTargets': [
                {'labels': {'job': job}, 'health': 'up', 'lastError': '',
                 'lastScrape': datetime.now(timezone.utc).isoformat()}
                for job in ('eventflow','log-ingestor')]}}).encode())
        class DatabaseBackend(phase3e_live.LiveBackend):
            captures=0
            lost=False
            def authorize(self): pass
            def local_preflight(self,path): pass
            def check_identity(self,alias,generation): pass
            def check_state_access(self,path): pass
            def remote(self,expected=None): return phase3e_remote.snapshot(expected or {})
            def preflight(self): return self.remote()
            def capture(self,cutoff,limit):
                self.captures+=1
                return [dict(metadata=dict(provider='Microsoft-Windows-Security-Auditing',channel='Security',
                            event_id=event_id,record_id=number,timestamp='2026-10-30T19:00:00.1234567Z',
                            **({'logon_type':2} if event_id!=4688 else {})),
                            bookmark=f'<BookmarkList><Bookmark Channel="Security" RecordId="{number}"/></BookmarkList>')
                        for number,event_id in ((1,4624),(2,4688))]
            def sender_ready(self,timeout): return client.get('/ready').json()['capabilities']['source_event_id']=='v1'
            def send(self,payload,timeout):
                response=client.post('/events',json=payload);response.raise_for_status()
                if not self.lost:
                    self.lost=True
                    raise TimeoutError('fabricated lost ACK after commit')
                return response.json()
            def close(self): return True
        from datetime import datetime, timezone
        with tempfile.TemporaryDirectory() as folder, \
             patch.object(phase3e_remote,'command',side_effect=fake_command), \
             patch.object(phase3e_remote,'ROOT',str(ROOT)), \
             patch.object(phase3e_remote,'build_opener',return_value=SimpleNamespace(open=open_metrics)), \
             patch('collectors.windows_security.windows_events.REAL_COLLECTION_APPROVED',True):
            backend=DatabaseBackend(Path('unused'),'a'*64)
            result=phase3e.run_trial(Path(folder)/'fresh','phase3e-db-fixture','phase3e-'+uuid.uuid4().hex,
                                    backend,now=lambda:datetime(2026,10,30,20,tzinfo=timezone.utc))
            self.assertEqual(result['status'],'success',result)
            self.assertEqual(result['posts'],4)
            self.assertTrue(result['duplicate_verified'])
            self.assertEqual(backend.captures,1)

    def test_phase3e_http_deadline_aborts_trickling_response_body(self):
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
        from collectors.windows_security.collector import UncertainDelivery

        class SlowResponse(BaseHTTPRequestHandler):
            def do_POST(self):
                self.rfile.read(int(self.headers['Content-Length']))
                self.send_response(200)
                self.send_header('Content-Length','65536')
                self.end_headers()
                try:
                    for _ in range(1024):
                        self.wfile.write(b' '*64)
                        self.wfile.flush()
                        time.sleep(0.02)  # Avoid socket inactivity timeouts.
                except (BrokenPipeError,ConnectionError):
                    pass

            def log_message(self,*args): pass

        server=ThreadingHTTPServer(('127.0.0.1',0),SlowResponse)
        thread=threading.Thread(target=server.serve_forever,daemon=True)
        thread.start()
        try:
            sender=LocalHttpSender(server.server_port,timeout=5)
            deadline=time.monotonic()+0.2
            sender.timeout_provider=lambda: max(0.001,deadline-time.monotonic())
            started=time.monotonic()
            with self.assertRaises(UncertainDelivery): sender({'fabricated':'deadline-test'})
            self.assertLess(time.monotonic()-started,1.5)
        finally:
            server.shutdown();server.server_close();thread.join(2)

    def test_phase3d_metadata_outbox_delivery_and_restart(self):
        from collectors.windows_security.windows_events import (
            open_outbox, parse_event_xml, normalize_security_event, stage_metadata_batch)
        fixture = json.loads((ROOT / 'collectors/windows_security/fixtures/phase3b.json').read_text())
        generation = 'metadata-api-' + uuid.uuid4().hex
        records, expected_ids = [], []
        for row in fixture['records']:
            event = parse_event_xml(row['xml'], fixture['host_alias'], generation)
            payload = normalize_security_event(event)[3]
            if payload is not None:
                expected_ids.append(payload['source_event_id'])
            metadata = {k: v for k, v in event.items() if k not in ('synthetic', 'host_alias', 'generation')}
            records.append(dict(metadata=metadata, bookmark=row['bookmark']))
        client = self.client
        class LocalTestSender:
            def idempotency_ready(self):
                return client.get('/ready').json()['capabilities']['source_event_id'] == 'v1'

            def __call__(self, payload):
                response = client.post('/events', json=payload)
                response.raise_for_status()
                return response.json()
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / 'metadata.sqlite3'
            box = open_outbox(path)
            try:
                self.assertEqual(stage_metadata_batch(box, records, fixture['host_alias'], generation), 3)
                self.assertEqual(box.flush(LocalTestSender()), 3)
                cursor = dict(box.db.execute('SELECT * FROM source_cursors').fetchone())
                receipts = [tuple(row) for row in box.db.execute('SELECT event_key,receipt FROM outbox ORDER BY rowid')]
            finally:
                box.close()
            box = open_outbox(path)
            try:
                self.assertEqual(stage_metadata_batch(box, records, fixture['host_alias'], generation), 0)
                self.assertEqual(box.flush(LocalTestSender()), 0)
                self.assertEqual(dict(box.db.execute('SELECT * FROM source_cursors').fetchone()), cursor)
                self.assertEqual([tuple(row) for row in box.db.execute('SELECT event_key,receipt FROM outbox ORDER BY rowid')], receipts)
            finally:
                box.close()
        for source_id in expected_ids:
            self.assertEqual(self.count(source_id), 1)
            with psycopg.connect(DSN) as conn:
                row = conn.execute('SELECT username,source_ip,raw_event FROM security_events WHERE source_event_id=%s', (source_id,)).fetchone()
                self.assertIsNone(row[0]); self.assertIsNone(row[1])
                self.assertNotIn('DO-NOT-PERSIST', json.dumps(row[2]))


if __name__ == '__main__':
    unittest.main()
