"""Windows 11 Event Log adapter; actual log access is locked pending approval.

Native input is allowlisted metadata only; XML is supported for fabricated fixtures.
No EventLog API is called during import, synthetic parsing, or unit tests.
"""

from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import xml.etree.ElementTree as ET

from .collector import Outbox


REAL_COLLECTION_APPROVED = False
POLICY = 'windows-security-3d-synthetic-metadata-v1'
REAL_POLICY = 'windows-security-3d-real-metadata-v1'
ANCHOR_VERSION = 'winsec-metadata-v1'
EVENTS = {4624: ('windows.logon_success', 'INFO'), 4625: ('windows.logon_failure', 'WARNING'),
          4688: ('windows.process_created', 'INFO')}
PROVIDER = 'Microsoft-Windows-Security-Auditing'
NS = {'e': 'http://schemas.microsoft.com/win/2004/08/events/event'}


def require_real_approval():
    if not REAL_COLLECTION_APPROVED:
        raise PermissionError('Actual Windows log collection is disabled pending explicit user approval')


def safe_xml(text):
    if not isinstance(text, str) or len(text.encode()) > 262144 or '<!DOCTYPE' in text.upper() or '<!ENTITY' in text.upper():
        raise ValueError('Unsafe or oversized event XML')
    return ET.fromstring(text)


def parse_event_xml(xml, host_alias, generation, synthetic=True):
    if synthetic is not True:
        raise PermissionError('Full event XML is permitted only for fabricated fixtures')
    root = safe_xml(xml)
    if root.tag != '{' + NS['e'] + '}Event':
        raise ValueError('Expected Windows Event XML')
    def text(path):
        value = root.findtext(path, namespaces=NS)
        if value is None:
            raise ValueError('Missing required event metadata')
        return value
    provider = root.find('e:System/e:Provider', NS)
    created = root.find('e:System/e:TimeCreated', NS)
    if provider is None or created is None:
        raise ValueError('Missing provider or timestamp')
    event = dict(synthetic=synthetic, host_alias=host_alias, generation=generation,
                 channel=text('e:System/e:Channel'), provider=provider.attrib.get('Name'),
                 event_id=int(text('e:System/e:EventID')), record_id=int(text('e:System/e:EventRecordID')),
                 timestamp=created.attrib['SystemTime'])
    # Read only the one allowlisted EventData field. Never render/copy Message,
    # Computer, usernames, network addresses, process names, or command lines.
    logon = root.find("e:EventData/e:Data[@Name='LogonType']", NS)
    if logon is not None:
        event['logon_type'] = int(logon.text or '')
    return event


def normalize_security_event(event):
    synthetic = event.get('synthetic') is True
    if not synthetic:
        require_real_approval()
    for name in ('host_alias', 'generation'):
        if not isinstance(event.get(name), str) or not re.fullmatch(r'[a-z0-9-]{1,48}', event[name]):
            raise ValueError('Stable nonidentifying alias/generation required')
    record = event.get('record_id')
    if type(record) is not int or record <= 0 or type(event.get('event_id')) is not int:
        raise ValueError('Invalid event or record identifier')
    # Windows TimeCreated uses seven fractional digits; normalize to six before
    # fromisoformat for Python 3.10 compatibility and stable API payloads.
    stamp = event['timestamp'].replace('Z', '+00:00')
    stamp = re.sub(r'(\.\d{6})\d+(?=[+-])', r'\1', stamp)
    stamp = datetime.fromisoformat(stamp)
    if stamp.utcoffset() is None:
        raise ValueError('Event timestamp must contain a timezone')
    stamp = stamp.astimezone(timezone.utc).isoformat().replace('+00:00', 'Z')
    stream = json.dumps([event['host_alias'], event['generation'], event['channel']], separators=(',', ':'))
    key = hashlib.sha256((stream + ':' + str(record)).encode()).hexdigest()
    spec = EVENTS.get(event['event_id'])
    if event['channel'] != 'Security' or event.get('provider') != PROVIDER or not spec:
        return stream, record, key, None
    if event['event_id'] == 4624 and event.get('logon_type') not in (2, 7, 10, 11):
        return stream, record, key, None
    prefix = 'Synthetic Windows Security event ' if synthetic else 'Windows Security event '
    payload = dict(source_event_id='winsec:v1:' + key, timestamp=stamp,
                   service='windows-security-collector', event_type=spec[0], severity=spec[1],
                   source_ip=None, username=None,
                   message=prefix + str(event['event_id']) + '; source_event_key=' + key)
    return stream, record, key, payload


def open_outbox(path, synthetic=True):
    if not synthetic:
        require_real_approval()
    def normalize_for_policy(event):
        if event.get('synthetic') is not synthetic:
            raise ValueError('Source mode does not match outbox policy')
        return normalize_security_event(event)
    return Outbox(path, policy=POLICY if synthetic else REAL_POLICY, normalizer=normalize_for_policy)


def stage_xml_batch(outbox, records, host_alias, generation, synthetic=True):
    if synthetic is not True:
        raise PermissionError('Full event XML is permitted only for fabricated fixtures')
    if not records:
        return 0
    if len(records) > 100:
        raise ValueError('Native batch exceeds 100 events')
    metadata_rows = []
    for row in records:
        event = parse_event_xml(row['xml'], host_alias, generation)
        metadata = {key: value for key, value in event.items()
                    if key not in ('synthetic', 'host_alias', 'generation')}
        metadata_rows.append(dict(metadata=metadata, bookmark=row['bookmark']))
    return stage_metadata_batch(outbox, metadata_rows, host_alias, generation)


def metadata_anchor(metadata):
    """Versioned ASCII wire identity; excludes bookmark formatting and private fields.

    The native timestamp retains all seven FILETIME fractional digits. This is
    deliberately distinct from the six-digit API payload normalization.
    """
    fields = ('channel', 'provider', 'event_id', 'record_id', 'timestamp')
    parts = [ANCHOR_VERSION, *(str(metadata[field]) for field in fields),
             str(metadata['logon_type']) if metadata.get('logon_type') is not None else '-']
    return hashlib.sha256('\n'.join(parts).encode('ascii')).hexdigest()


def validate_bookmark(text, record_id):
    if not isinstance(text, str) or len(text) > 8192:
        raise ValueError('Invalid native bookmark')
    bookmark = safe_xml(text)
    if bookmark.tag != 'BookmarkList' or len(bookmark) != 1 or bookmark[0].tag != 'Bookmark':
        raise ValueError('Invalid native bookmark')
    if bookmark[0].attrib.get('Channel') != 'Security' or bookmark[0].attrib.get('RecordId') != str(record_id):
        raise ValueError('Bookmark and staged record disagree')


def stage_metadata_batch(outbox, records, host_alias, generation, synthetic=True):
    if not synthetic:
        require_real_approval()
    if not isinstance(records, list) or len(records) > 100:
        raise ValueError('Invalid bounded metadata batch')
    if not records:
        return 0
    events = []
    required = {'channel', 'provider', 'event_id', 'record_id', 'timestamp'}
    for row in records:
        if not isinstance(row, dict) or set(row) != {'metadata', 'bookmark'}:
            raise ValueError('Unexpected native record fields')
        metadata = row['metadata']
        if not isinstance(metadata, dict) or not required <= metadata.keys() or metadata.keys() - required - {'logon_type'}:
            raise ValueError('Unexpected metadata fields')
        if (type(metadata['record_id']) is not int or not 0 < metadata['record_id'] <= 2**63 - 1
                or type(metadata['event_id']) is not int
                or not isinstance(metadata['timestamp'], str)
                or not re.fullmatch(r'\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{7}Z', metadata['timestamp'])
                or metadata.get('logon_type') is not None and type(metadata['logon_type']) is not int):
            raise ValueError('Invalid native metadata')
        if not synthetic and (metadata['channel'] != 'Security' or metadata['provider'] != PROVIDER
                              or metadata['event_id'] not in EVENTS
                              or metadata['event_id'] == 4624 and type(metadata.get('logon_type')) is not int
                              or metadata['event_id'] == 4688 and 'logon_type' in metadata):
            raise ValueError('Unexpected native source metadata')
        validate_bookmark(row['bookmark'], metadata['record_id'])
        event = dict(metadata, synthetic=synthetic, host_alias=host_alias, generation=generation)
        normalize_security_event(event)  # Validate even filtered records before any transaction.
        events.append(event)
    stream = normalize_security_event(events[-1])[0]
    cursor = dict(stream=stream, record_id=events[-1]['record_id'], bookmark=records[-1]['bookmark'],
                  anchor_hash=metadata_anchor(records[-1]['metadata']))
    return outbox.stage(events, cursor=cursor)


class WindowsEventSource:
    """Native .NET EventLogReader bridge. Construction itself enforces the lock."""

    def __init__(self, host_alias, generation, start='resume'):
        require_real_approval()  # before platform checks or subprocess creation
        if os.name != 'nt':
            raise RuntimeError('Native source requires Windows 11')
        if start not in ('resume', 'oldest'):
            raise ValueError('Explicit start policy required')
        self.host_alias, self.generation, self.start = host_alias, generation, start

    def capture(self, outbox, limit=20):
        require_real_approval()
        if outbox.policy != REAL_POLICY:
            raise ValueError('Native collection requires a distinct approved real-event outbox')
        if type(limit) is not int or not 1 <= limit <= 100:
            raise ValueError('Batch limit must be 1–100')
        stream = json.dumps([self.host_alias, self.generation, 'Security'], separators=(',', ':'))
        row = outbox.db.execute('SELECT * FROM source_cursors WHERE stream=?', (stream,)).fetchone()
        checkpoint = outbox.db.execute('SELECT record_id FROM checkpoints WHERE stream=?', (stream,)).fetchone()
        if ((row is None) != (checkpoint is None)
                or row is not None and row['record_id'] != checkpoint['record_id']):
            raise ValueError('Capture checkpoint and native cursor require reconciliation')
        if row is None and self.start != 'oldest':
            raise ValueError('No bookmark: approve an explicit initial position before reading')
        if row:
            validate_bookmark(row['bookmark'], row['record_id'])
        config = dict(limit=limit, start=self.start, cursor=dict(row) if row else None,
                      anchor_version=ANCHOR_VERSION)
        script = Path(__file__).with_name('read_security_events.ps1')
        executable = str(Path(os.environ['SystemRoot']) / 'System32/WindowsPowerShell/v1.0/powershell.exe')
        result = subprocess.run([executable, '-NoProfile', '-NonInteractive', '-File', str(script)],
                                input=json.dumps(config), capture_output=True, text=True, encoding='utf-8', timeout=45)
        if result.returncode:
            raise RuntimeError('Windows reader stopped: permissions, stale bookmark or source gap; details suppressed')
        try:
            records = json.loads(result.stdout)
            if not isinstance(records, list) or len(records) > limit:
                raise ValueError('Reader exceeded requested batch limit')
            return stage_metadata_batch(outbox, records, self.host_alias, self.generation, synthetic=False)
        except (ValueError, KeyError, TypeError, ET.ParseError):
            raise ValueError('Windows reader returned invalid metadata; details suppressed') from None
