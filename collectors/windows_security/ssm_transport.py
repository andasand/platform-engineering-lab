"""Managed, private SSM transport. Current release permits synthetic payloads only."""

import ipaddress
import json
import os
from pathlib import Path
import re
import shutil
import signal
import socket
import subprocess
import threading
import time

from .collector import PermanentRejection
from .local_transport import LocalHttpSender


ACCOUNT = '598387452073'
REGION = 'us-east-2'
PROFILE = 'platform-lab'
INSTANCE = 'i-0ae38585502b57a05'
REMOTE_PORT = 8002
AWS_TRANSMISSION_APPROVED = False


def require_aws_approval():
    if not AWS_TRANSMISSION_APPROVED:
        raise PermissionError('AWS transmission is disabled pending explicit user approval')


def validate_listeners(listeners):
    if not listeners or any(not ipaddress.ip_address(row['address']).is_loopback or not row['owned'] for row in listeners):
        raise RuntimeError('Forwarded port is not exclusively loopback and owned by this session')


class SsmTunnel:
    def __init__(self, local_port=18002, timeout=45):
        if type(local_port) is not int or not 0 <= local_port <= 65535:
            raise ValueError('Invalid local port')
        self.port, self.timeout = local_port, timeout
        self.process = None
        self.session_id = None
        self.thread = None
        self.aws = None
        self.timeout_provider = None

    def _timeout(self, maximum):
        return self.timeout_provider(maximum) if self.timeout_provider is not None else maximum

    def _aws(self, *args):
        require_aws_approval()
        result = subprocess.run([self.aws, *args, '--profile', PROFILE, '--region', REGION, '--output', 'json'],
                                capture_output=True, timeout=self._timeout(60))
        if result.returncode:
            raise RuntimeError('AWS session operation failed; credential-bearing diagnostics suppressed')
        return json.loads(result.stdout)

    def _listeners(self):
        if os.name == 'nt':
            command = r'''
$ErrorActionPreference='Stop'
$rootId=ROOT_ID
$rows=@(Get-NetTCPConnection -State Listen -LocalPort LOCAL_PORT | ForEach-Object {
    $cursorId=[int]$_.OwningProcess
    $owned=$false
    for($i=0;$i -lt 8;$i++) {
        if($cursorId -eq $rootId) {$owned=$true;break}
        $proc=Get-CimInstance Win32_Process -Filter "ProcessId=$cursorId"
        if($null -eq $proc -or $proc.ParentProcessId -eq 0) {break}
        $cursorId=[int]$proc.ParentProcessId
    }
    @{address=$_.LocalAddress;owned=$owned}
})
ConvertTo-Json -InputObject $rows -Compress
'''.replace('ROOT_ID', str(self.process.pid)).replace('LOCAL_PORT', str(self.port))
            executable = str(Path(os.environ['SystemRoot']) / 'System32/WindowsPowerShell/v1.0/powershell.exe')
            result = subprocess.run([executable, '-NoProfile', '-NonInteractive', '-Command', command],
                                    capture_output=True, text=True, timeout=self._timeout(15))
            if result.returncode:
                return []
            return json.loads(result.stdout)
        if not Path('/proc').exists() or shutil.which('ss') is None:
            raise RuntimeError('Listener verification requires Windows or Linux with ss')
        result = subprocess.run(['ss', '-H', '-ltnp', 'sport = :' + str(self.port)],
                                capture_output=True, text=True, timeout=self._timeout(10), check=True)
        rows = []
        for line in result.stdout.splitlines():
            columns = line.split()
            address = columns[3].rsplit(':', 1)[0].strip('[]')
            owners = [int(value) for value in re.findall(r'pid=(\d+)', line)]
            owned = bool(owners)
            for owner in owners:
                try:
                    owned = owned and os.getpgid(owner) == self.process.pid
                except ProcessLookupError:
                    owned = False
            rows.append(dict(address=address, owned=owned))
        return rows

    def assert_alive(self):
        if self.process is None or self.process.poll() is not None:
            raise RuntimeError('Managed SSM session is unavailable; no direct fallback')
        validate_listeners(self._listeners())

    def __enter__(self):
        require_aws_approval()  # Before CLI, credentials, sockets or session creation.
        self.aws = shutil.which('aws')
        if not self.aws or not shutil.which('session-manager-plugin'):
            raise RuntimeError('AWS CLI and Session Manager plugin are required')
        if os.name != 'nt' and not Path('/proc').exists():
            raise RuntimeError('Only Windows and Linux/WSL2 listener verification is implemented')
        if self._aws('sts', 'get-caller-identity')['Account'] != ACCOUNT:
            raise RuntimeError('AWS account does not match approved target')
        # Reject occupied ports before opening the session; no attaching to an
        # arbitrary existing local listener. Reverify owner and bind addresses.
        with socket.socket() as reservation:
            reservation.bind(('127.0.0.1', self.port))
            self.port = reservation.getsockname()[1]
        command = [self.aws, 'ssm', 'start-session', '--profile', PROFILE, '--region', REGION,
                   '--target', INSTANCE, '--document-name', 'AWS-StartPortForwardingSession',
                   '--parameters', json.dumps({'portNumber': [str(REMOTE_PORT)], 'localPortNumber': [str(self.port)]})]
        options = {'creationflags': subprocess.CREATE_NEW_PROCESS_GROUP} if os.name == 'nt' else {'start_new_session': True}
        self.process = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                        stderr=subprocess.DEVNULL, text=True, **options)
        def consume():
            for line in self.process.stdout:
                match = re.search(r'Starting session with SessionId: ([A-Za-z0-9_-]+)', line)
                if match:
                    self.session_id = match.group(1)
        self.thread = threading.Thread(target=consume, daemon=True)
        self.thread.start()
        try:
            deadline = time.monotonic() + self._timeout(self.timeout)
            while time.monotonic() < deadline:
                self._timeout(1)
                if self.process.poll() is not None:
                    raise RuntimeError('SSM session exited before forwarding was ready')
                listeners = self._listeners()
                if listeners and self.session_id:
                    validate_listeners(listeners)
                    return self
                time.sleep(self._timeout(0.25))
            raise RuntimeError('SSM port forwarding did not become ready')
        except BaseException:
            self.close()
            raise

    def close(self):
        try:
            if self.session_id:
                self._aws('ssm', 'terminate-session', '--session-id', self.session_id)
                self.session_id = None
        finally:
            if self.process is not None:
                if os.name == 'nt':
                    if self.process.poll() is None:
                        subprocess.run(['taskkill.exe', '/PID', str(self.process.pid), '/T', '/F'],
                                       capture_output=True, timeout=self._timeout(15))
                else:
                    try:
                        os.killpg(self.process.pid, signal.SIGTERM)
                    except ProcessLookupError:
                        pass
                try:
                    self.process.wait(timeout=self._timeout(10))
                except subprocess.TimeoutExpired:
                    if os.name != 'nt':
                        os.killpg(self.process.pid, signal.SIGKILL)
                    self.process.wait(timeout=self._timeout(5))
                if self.thread:
                    self.thread.join(timeout=self._timeout(2))
            self.process = None

    def __exit__(self, *args):
        self.close()


class SsmSender:
    def __init__(self, tunnel, timeout=10, allow_real=False):
        if allow_real:
            from .windows_events import require_real_approval
            require_real_approval()
        self.tunnel = tunnel
        self.allow_real = allow_real
        self.http = LocalHttpSender(tunnel.port, timeout=timeout)

    def idempotency_ready(self):
        require_aws_approval()
        self.tunnel.assert_alive()
        return self.http.idempotency_ready()

    def __call__(self, payload):
        if self.allow_real:
            from .windows_events import require_real_approval
            require_real_approval()
        if not self.allow_real and not payload.get('message', '').startswith('Synthetic Windows Security event '):
            raise PermanentRejection('Actual-event transmission is disabled pending explicit approval')
        require_aws_approval()
        self.tunnel.assert_alive()
        return self.http(payload)
