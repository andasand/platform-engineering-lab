"""Gated production adapters for Phase 3E. Imports do no I/O or gate changes."""
from datetime import datetime, timezone
import errno
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import socket
import subprocess
import time

from . import ssm_transport as ssm
from . import windows_events as win
from .phase3e import require, StopTrial, RUN_SECONDS, CLEANUP_RESERVE_SECONDS
from .phase3e_remote import canonical_payload, canonical_services, services_digest

REVISION = 'be5fd6dec0cb85f9f3199944a45f0390b12b982c'
BASELINE_IDS = [1, 2, 3, 6, 10, 12, 13]
CODE_FILES = ('collectors/windows_security/phase3e.py', 'collectors/windows_security/phase3e_live.py',
              'collectors/windows_security/phase3e_remote.py', 'collectors/windows_security/phase3e_metadata.ps1',
              'collectors/windows_security/read_security_events.ps1', 'collectors/windows_security/security_metadata.ps1',
              'collectors/windows_security/windows_events.py', 'collectors/windows_security/collector.py',
              'collectors/windows_security/ssm_transport.py', 'collectors/windows_security/local_transport.py',
              'collectors/windows_security/phase3b.py')
ROOT = Path(__file__).resolve().parents[2]


def file_hash(path, check=None):
    h = hashlib.sha256()
    with Path(path).open('rb') as source:
        for chunk in iter(lambda: source.read(1048576), b''):
            if check is not None:
                check()
            h.update(chunk)
    return h.hexdigest()


def stable_baseline(snapshot):
    result = {k: snapshot[k] for k in ('records', 'count', 'column_ok', 'constraint_ok', 'schema_sha256', 'services', 'revision', 'api_sha256')}
    result['services'] = canonical_services(result['services'])
    return result


def baseline_digest(snapshot):
    return hashlib.sha256(json.dumps(stable_baseline(snapshot), sort_keys=True, separators=(',', ':')).encode()).hexdigest()


def healthy(snapshot):
    require(snapshot['column_ok'] is True and snapshot['constraint_ok'] is True
            and snapshot['scrapes_ok'] is True and snapshot['revision'] == REVISION, 'preflight_failed')
    require([s['name'] for s in snapshot['services']] == ['postgres', 'eventflow', 'log-ingestor', 'prometheus', 'grafana']
            and all(s['status'] == 'running' and s['health'] == 'healthy' for s in snapshot['services']), 'preflight_failed')
    require(type(snapshot['sequence']) is int and snapshot['sequence'] >= max((r['id'] for r in snapshot['records']), default=0), 'baseline_changed')


class LiveBackend:
    synthetic = False

    def __init__(self, approval_path, approval_sha256):
        self.approval_path, self.approval_hash = Path(approval_path), approval_sha256
        self.tunnel = self.sender = None
        self.approval = None
        self.command_id = None
        self.deadline = None
        self._captured = False
        self._port = None
        self._last_sequence = None
        self._preflight_complete = False
        self.run_budget = None
        self._closing = False

    def io_timeout(self, maximum=10):
        if self._closing:
            maximum = min(maximum, 10)  # Reserve time for local teardown too.
        if self.run_budget is None:  # Direct fabricated adapter tests only.
            return maximum
        return self.run_budget.remaining(maximum, cleanup=self._closing)

    def checked_hash(self, path):
        self.io_timeout()
        return file_hash(path, self.io_timeout)

    def check_sequence(self, snapshot):
        value = snapshot['sequence']
        require(type(value) is int and (self._last_sequence is None or value >= self._last_sequence), 'baseline_changed')
        self._last_sequence = value

    def authorize(self):
        win.require_real_approval()
        ssm.require_aws_approval()
        require(os.name == 'nt', 'preflight_failed')
        require(bool(re.fullmatch(r'[a-f0-9]{64}', self.approval_hash)), 'preflight_failed')
        require(self.checked_hash(self.approval_path) == self.approval_hash, 'preflight_failed')
        self.approval = json.loads(self.approval_path.read_text(encoding='utf-8'))
        a = self.approval
        require(a['scope'] == 'phase3e-one-shot-v2' and a['max_events'] == 10
                and a.get('run_limits') == dict(total_seconds=RUN_SECONDS, cleanup_reserve_seconds=CLEANUP_RESERVE_SECONDS)
                and a['quiet_window_confirmed'] is True and a['destination'] == dict(account=ssm.ACCOUNT, region=ssm.REGION, instance=ssm.INSTANCE, port=ssm.REMOTE_PORT, profile=ssm.PROFILE), 'preflight_failed')
        require(set(a['code_sha256']) == set(CODE_FILES), 'preflight_failed')
        require(all(self.checked_hash(ROOT / name) == a['code_sha256'][name] for name in CODE_FILES), 'preflight_failed')
        # The independent PowerShell gate must ALSO have been explicitly reviewed
        # and approved. No Python code patches it or supplies a bypass parameter.

    def native(self, config):
        win.require_real_approval()
        exe = Path(os.environ['SystemRoot']) / 'System32/WindowsPowerShell/v1.0/powershell.exe'
        timeout = self.io_timeout(45)
        if config['phase'] == '3e':
            config = dict(config, capture_timeout_seconds=timeout)
        result = subprocess.run([str(exe), '-NoProfile', '-NonInteractive', '-File', str(Path(__file__).with_name('read_security_events.ps1'))],
                                input=json.dumps(config), text=True, encoding='utf-8', capture_output=True, timeout=timeout)
        require(result.returncode == 0, 'preflight_failed' if config['phase'] == '3e_preflight' else 'source_validation_failed')
        return json.loads(result.stdout)

    def local_preflight(self, path):
        base = Path(os.environ['LOCALAPPDATA']) / 'PlatformEngineeringLab' / 'phase3e'
        require(path.is_absolute() and path.parent.resolve() == base.resolve() and base.is_dir(), 'preflight_failed')
        require(str(path.resolve()) == self.approval['state_dir'], 'preflight_failed')
        self.expected_alias = self.approval['host_alias']
        self.expected_generation = self.approval['generation']
        result = self.native(dict(phase='3e_preflight', parent=str(base)))
        require(result == {'token_ok': True, 'directory_ok': True}, 'preflight_failed')

    def check_identity(self, alias, generation):
        require(alias == self.expected_alias and generation == self.expected_generation, 'preflight_failed')

    def check_state_access(self, path):
        require(not path.is_symlink() and path.parent.is_dir(), 'preflight_failed')
        result = self.native(dict(phase='3e_preflight', parent=str(path.parent), state_path=str(path)))
        require(result == {'token_ok': True, 'directory_ok': True}, 'preflight_failed')

    def aws(self, *args):
        ssm.require_aws_approval()
        exe = shutil.which('aws')
        require(exe is not None, 'preflight_failed')
        result = subprocess.run([exe, *args, '--profile', ssm.PROFILE, '--region', ssm.REGION, '--output', 'json'],
                                capture_output=True, text=True, timeout=self.io_timeout(30))
        require(result.returncode == 0, 'preflight_failed')
        return json.loads(result.stdout)

    def remote(self, expected=None):
        # A fixed, reviewed standard-library verifier; JSON args are shell-quoted,
        # not interpolated as shell/SQL. No file transfer, deployment or raw output.
        code = Path(__file__).with_name('phase3e_remote.py').read_text(encoding='utf-8')
        command = 'python3 -c ' + shlex.quote(code) + ' ' + shlex.quote(json.dumps(expected or {}, separators=(',', ':')))
        execution_seconds = max(1, min(90, int(self.io_timeout(90))))
        result = self.aws('ssm', 'send-command', '--instance-ids', ssm.INSTANCE,
                          '--document-name', 'AWS-RunShellScript', '--timeout-seconds', '120',
                          '--parameters', json.dumps({'commands': [command], 'executionTimeout': [str(execution_seconds)]}))
        self.command_id = result['Command']['CommandId']
        end = time.monotonic() + 100
        while time.monotonic() < end:
            self.io_timeout()
            response = self.aws('ssm', 'list-command-invocations', '--command-id', self.command_id, '--instance-id', ssm.INSTANCE, '--details')
            rows = response['CommandInvocations']
            if rows and rows[0]['Status'] not in ('Pending', 'InProgress', 'Delayed'):
                require(rows[0]['Status'] == 'Success', 'verification_failed')
                self.command_id = None
                plugins = rows[0]['CommandPlugins']
                require(len(plugins) == 1 and plugins[0]['ResponseCode'] == 0, 'verification_failed')
                value = json.loads(plugins[0]['Output'])
                require('status' not in value, 'verification_failed')
                return value
            time.sleep(self.io_timeout(1))
        raise StopTrial('verification_failed')

    def preflight(self):
        self._preflight_complete = False
        require(self.aws('sts', 'get-caller-identity')['Account'] == ssm.ACCOUNT, 'destination_mismatch')
        nodes = self.aws('ssm', 'describe-instance-information', '--filters', json.dumps([{'Key': 'InstanceIds', 'Values': [ssm.INSTANCE]}]))['InstanceInformationList']
        require(len(nodes) == 1 and nodes[0]['InstanceId'] == ssm.INSTANCE and nodes[0]['PingStatus'] == 'Online', 'preflight_failed')
        self.tunnel = ssm.SsmTunnel(local_port=0)
        self.tunnel.timeout_provider = self.io_timeout
        self.tunnel.__enter__()
        self._port = self.tunnel.port
        self.sender = ssm.SsmSender(self.tunnel, allow_real=True)
        self.sender.http.timeout_provider = self.request_timeout
        self.tunnel.assert_alive()
        require(self.sender.http.request('/health').get('status') == 'healthy' and self.sender.idempotency_ready(), 'preflight_failed')
        observed = self.remote()
        healthy(observed)
        self.check_sequence(observed)
        require([r['id'] for r in observed['records']] == BASELINE_IDS and observed['count'] == 7 and not observed['trial'], 'baseline_changed')
        require(baseline_digest(observed) == baseline_digest(self.approval['baseline']), 'baseline_changed')
        recovery = self.approval['recovery']
        require(recovery['encrypted'] is True and recovery['isolated_restore_verified'] is True
                and recovery['baseline_sha256'] == baseline_digest(observed)
                and self.checked_hash(recovery['archive_path']) == recovery['archive_sha256']
                and self.checked_hash(recovery['restore_evidence_path']) == recovery['restore_evidence_sha256'], 'recovery_failed')
        evidence = json.loads(Path(recovery['restore_evidence_path']).read_text(encoding='utf-8'))
        require(evidence['isolated_restore_verified'] is True and evidence['baseline_sha256'] == recovery['baseline_sha256']
                and evidence['archive_sha256'] == recovery['archive_sha256'], 'recovery_failed')
        self._preflight_complete = True
        return observed

    def capture(self, cutoff, limit):
        self.io_timeout()
        require(self._preflight_complete and not self._captured and limit == 10, 'source_validation_failed')
        self._captured = True
        return self.native(dict(phase='3e', cutoff_utc=cutoff, limit=10, cursor=None))

    def before_delivery(self, baseline, payloads):
        expected = {p['source_event_id']: {'digest': canonical_payload(p)} for p in payloads}
        current = self.remote(expected)
        healthy(current)
        self.check_sequence(current)
        require(baseline_digest(current) == baseline_digest(baseline) and not current['trial']
                and current['sequence'] >= baseline['sequence'], 'baseline_changed')

    def request_timeout(self):
        if self.deadline is None:
            return self.io_timeout(10)
        remaining = self.deadline - time.monotonic()
        require(remaining > 0, 'delivery_deadline')
        return min(self.io_timeout(10), remaining)

    def sender_ready(self, timeout):
        self.sender.http.timeout = timeout
        return self.sender.idempotency_ready()

    def send(self, payload, timeout):
        self.sender.http.timeout = timeout
        return self.sender(payload)

    def verify(self, baseline, payloads, receipts):
        expected = {p['source_event_id']: {'digest': canonical_payload(p)} for p in payloads}
        current = self.remote(expected)
        healthy(current)
        self.check_sequence(current)
        before = {r['id']: r['digest'] for r in baseline['records']}
        after = {r['id']: r['digest'] for r in current['records']}
        require(all(after.get(k) == v for k, v in before.items())
                and current['count'] == baseline['count'] + len(expected)
                and current['sequence'] >= baseline['sequence']
                and services_digest(current['services']) == services_digest(baseline['services'])
                and current['api_sha256'] == baseline['api_sha256'], 'verification_failed')
        require(current['schema_sha256'] == baseline['schema_sha256'], 'verification_failed')
        require(set(current['trial']) == set(expected) and all(v['ok'] is True and v['id'] == receipts[k] for k, v in current['trial'].items()), 'privacy_failed')
        return current['records']

    def close(self):
        self._preflight_complete = False
        self._closing = True
        ok = True
        if self.command_id is not None:
            try:
                self.aws('ssm', 'cancel-command', '--command-id', self.command_id, '--instance-ids', ssm.INSTANCE)
                self.command_id = None
            except BaseException:
                ok = False
        if self.tunnel is not None:
            session = self.tunnel.session_id
            try:
                self.tunnel.close()
            except BaseException:
                ok = False
            # __enter__ may reserve a port and fail before assigning _port here.
            port = self._port or getattr(self.tunnel, 'port', None)
            if type(port) is int and 0 < port <= 65535:
                for family, address in ((socket.AF_INET, '127.0.0.1'), (socket.AF_INET6, '::1')):
                    try:
                        with socket.socket(family, socket.SOCK_STREAM) as probe:
                            probe.settimeout(self.io_timeout(1))
                            result = probe.connect_ex((address, port))
                            # Only connection refusal establishes no listener.
                            if result not in (errno.ECONNREFUSED, 10061):
                                ok = False
                    except OSError as exc:
                        # A platform without IPv6 cannot have an IPv6 listener.
                        if family != socket.AF_INET6 or exc.errno not in (errno.EAFNOSUPPORT, errno.EPROTONOSUPPORT, 10047):
                            ok = False
                if not ok:
                    self.pending_port = port
            if not ok and session:
                # Protected local reconciliation artifact, never console output.
                self.pending_session = session
        return ok
