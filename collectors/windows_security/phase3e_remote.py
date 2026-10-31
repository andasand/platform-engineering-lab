"""Read-only remote verifier, executed in memory via SSM; never install on host.

Only fixed Compose/SQL/HTTP reads. Raw rows stay in this remote process memory;
stdout contains IDs/digests, schema flags and service/scrape evidence only.
"""
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
from urllib.request import ProxyHandler, build_opener

ROOT = '/opt/platform-engineering-lab'
COMPOSE = ['docker', 'compose', '--project-directory', ROOT, '--env-file', ROOT + '/.env',
           '-f', ROOT + '/compose.yaml', '-f', ROOT + '/infra/deploy/compose.aws.yaml']
SERVICES = ('postgres', 'eventflow', 'log-ingestor', 'prometheus', 'grafana')
FIELDS = {'source_event_id', 'timestamp', 'service', 'event_type', 'severity', 'source_ip', 'username', 'message'}


def canonical_services(services):
    """Ignore mount-list order only; retain every mount field and option exactly."""
    result = []
    for service in services:
        item = dict(service)
        if 'mounts' in item:
            mounts = item['mounts']
            if not isinstance(mounts, list) or any(not isinstance(m, dict) or not isinstance(m.get('Destination'), str) for m in mounts):
                raise ValueError('mount_format')
            if len({m['Destination'] for m in mounts}) != len(mounts):
                raise ValueError('mount_duplicate')
            item['mounts'] = sorted((dict(m) for m in mounts), key=lambda m: json.dumps(m, sort_keys=True, separators=(',', ':')))
        result.append(item)
    return result


def canonical_payload(payload):
    p = dict(payload)
    p['timestamp'] = datetime.fromisoformat(p['timestamp'].replace('Z', '+00:00')).astimezone(timezone.utc).isoformat()
    return hashlib.sha256(json.dumps(p, sort_keys=True, separators=(',', ':')).encode()).hexdigest()


def services_digest(services):
    return hashlib.sha256(json.dumps(canonical_services(services), sort_keys=True, separators=(',', ':')).encode()).hexdigest()


def command(argv):
    r = subprocess.run(argv, capture_output=True, text=True, timeout=25)
    if r.returncode:
        raise RuntimeError('remote_check_failed')
    return r.stdout.strip()


def snapshot(expected):
    if not isinstance(expected, dict) or len(expected) > 10 or any(not re.fullmatch(r'winsec:v1:[a-f0-9]{64}', k) for k in expected):
        raise ValueError('remote_scope')
    # One repeatable-read, read-only transaction. No credentials in arguments.
    sql = """BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL TIME ZONE 'UTC'; SET LOCAL statement_timeout='10s';
SELECT json_build_object(
 'rows', (SELECT coalesce(json_agg(to_jsonb(e) ORDER BY id),'[]'::json) FROM public.security_events e),
 'column_ok', EXISTS(SELECT 1 FROM pg_attribute WHERE attrelid='public.security_events'::regclass AND attname='source_event_id' AND atttypid='text'::regtype AND NOT attnotnull AND NOT attisdropped),
 'constraint_ok', EXISTS(SELECT 1 FROM pg_constraint c JOIN pg_index i ON i.indexrelid=c.conindid WHERE c.conrelid='public.security_events'::regclass AND c.conname='security_events_source_event_id_key' AND c.contype='u' AND c.convalidated AND NOT c.condeferrable AND i.indisvalid AND c.conkey=ARRAY[(SELECT attnum FROM pg_attribute WHERE attrelid='public.security_events'::regclass AND attname='source_event_id')]),
 'schema', json_build_object(
   'columns', (SELECT json_agg(json_build_array(attname,format_type(atttypid,atttypmod),attnotnull,attidentity,attgenerated) ORDER BY attnum) FROM pg_attribute WHERE attrelid='public.security_events'::regclass AND attnum>0 AND NOT attisdropped),
   'constraints', (SELECT json_agg(json_build_array(conname,pg_get_constraintdef(oid),convalidated) ORDER BY conname) FROM pg_constraint WHERE conrelid='public.security_events'::regclass),
   'indexes', (SELECT json_agg(indexdef ORDER BY indexname) FROM pg_indexes WHERE schemaname='public' AND tablename='security_events')),
 'sequence', (SELECT last_value FROM public.security_events_id_seq)); COMMIT;"""
    # psql returns one JSON object; SQL transaction command tags suppressed by -q.
    raw = command(COMPOSE + ['exec', '-T', 'postgres', 'sh', '-c',
                  'exec psql -X -qAt -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "$1"', 'sh', sql])
    db = json.loads(raw)
    db['schema_sha256'] = hashlib.sha256(json.dumps(db.pop('schema'), sort_keys=True, separators=(',', ':')).encode()).hexdigest()
    fingerprints, trial = [], {}
    for row in db.pop('rows'):
        # Fingerprints are formatting-independent across runs of this same verifier.
        digest = hashlib.sha256(json.dumps(row, sort_keys=True, separators=(',', ':')).encode()).hexdigest()
        fingerprints.append({'id': row['id'], 'digest': digest})
        key = row.get('source_event_id')
        if key in expected:
            p = row['raw_event']
            spec = {'windows.logon_success': ('4624', 'INFO'), 'windows.logon_failure': ('4625', 'WARNING'), 'windows.process_created': ('4688', 'INFO')}
            kind = p.get('event_type') if isinstance(p, dict) else None
            ok = isinstance(p, dict) and set(p) == FIELDS and kind in spec
            if ok:
                number, severity = spec[kind]
                ok = (p['source_event_id'] == key and p['service'] == 'windows-security-collector'
                      and p['severity'] == severity and p['source_ip'] is None and p['username'] is None
                      and p['message'] == f'Windows Security event {number}; source_event_key={key[10:]}'
                      and row['source_ip'] is None and row['username'] is None
                      and all(row[k] == p[k] for k in ('service', 'event_type', 'severity', 'message'))
                      and datetime.fromisoformat(row['event_time']).astimezone(timezone.utc) == datetime.fromisoformat(p['timestamp'].replace('Z', '+00:00')).astimezone(timezone.utc)
                      and canonical_payload(p) == expected[key]['digest'])
            if key in trial:
                ok = False
            trial[key] = {'id': row['id'], 'ok': ok, 'digest': digest}
    services = []
    for name in SERVICES:
        cid = command(COMPOSE + ['ps', '-q', name])
        if not re.fullmatch(r'[a-f0-9]{12,64}', cid):
            raise RuntimeError('service_failed')
        fmt = '{{json .Id}}|{{json .Image}}|{{json .State.Status}}|{{json .State.Health.Status}}|{{json .State.StartedAt}}|{{json .RestartCount}}|{{json .Mounts}}'
        parts = [json.loads(v) for v in command(['docker', 'inspect', '--format', fmt, cid]).split('|')]
        services.append(dict(zip(('id', 'image', 'status', 'health', 'started', 'restarts', 'mounts'), parts), name=name))
    opener = build_opener(ProxyHandler({}))
    with opener.open('http://127.0.0.1:9090/api/v1/targets?state=active', timeout=5) as response:
        targets = json.load(response)['data']['activeTargets']
    fresh = True
    for job in ('eventflow', 'log-ingestor'):
        matches = [t for t in targets if t.get('labels', {}).get('job') == job]
        if len(matches) != 1:
            fresh = False
            continue
        target = matches[0]
        stamp = target['lastScrape']
        stamp = re.sub(r'(\.\d{6})\d+(?=Z|[+-])', r'\1', stamp)
        age = (datetime.now(timezone.utc) - datetime.fromisoformat(stamp.replace('Z', '+00:00'))).total_seconds()
        fresh = fresh and target.get('health') == 'up' and not target.get('lastError') and 0 <= age <= 45
    return dict(db, records=fingerprints, count=len(fingerprints), trial=trial, services=services,
                scrapes_ok=bool(fresh), revision=command(['git', '-C', ROOT, 'rev-parse', 'HEAD']),
                api_sha256=hashlib.sha256(Path(ROOT, 'services/log-ingestor/main.py').read_bytes()).hexdigest())


def main():
    try:
        expected = json.loads(sys.argv[1])
        print(json.dumps(snapshot(expected), sort_keys=True))
    except Exception:
        print('{"status":"remote_check_failed"}')
        return 1
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
