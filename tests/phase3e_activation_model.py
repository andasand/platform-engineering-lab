"""Executable design model ONLY: fabricated approvals and three fake gates.

Not imported by the collector and cannot arm its Python or PowerShell gates.
There is deliberately no production adapter, native launch, socket or AWS code.
"""
from contextlib import contextmanager
import hashlib
import json
import math
import os
from pathlib import Path
import re
import stat
import time

SCOPE = 'phase3e-activation-design-synthetic-v1'
DESTINATION = dict(account='000000000000', region='synthetic-region',
                   instance='i-fabricated', profile='synthetic-only', port=8002)
KEYS = {'scope', 'synthetic', 'approved', 'approval_id', 'state_id', 'not_before',
        'expires_at', 'destination', 'code_sha256', 'max_events', 'run_limits'}


class Rejected(Exception):
    """Fixed identifiers only; no approval content or path in errors."""


def require(ok, code='approval_invalid'):
    if not ok:
        raise Rejected(code)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def same_json(left, right):
    return json.dumps(left, sort_keys=True, allow_nan=False) == json.dumps(right, sort_keys=True, allow_nan=False)


def unique_keys(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result)
        result[key] = value
    return result


def read_regular(path):
    path = Path(path)
    require(not path.is_symlink() and stat.S_ISREG(path.stat().st_mode))
    with path.open('rb') as source:
        data = source.read(65537)
    require(len(data) <= 65536)
    return data


class FakeGateBank:
    """Dictionary simulation: no references to production gate variables."""
    def __init__(self):
        self.values = dict(collection=False, transmission=False, native=False)

    def disarm(self):
        self.values = dict.fromkeys(self.values, False)


class ActivationModel:
    def __init__(self, claims, code_files, *, clock=time.monotonic, wall_clock=time.time):
        self.claims = Path(claims)
        require(self.claims.is_dir() and not self.claims.is_symlink())
        self.code_files = dict(code_files)
        self.clock, self.wall_clock = clock, wall_clock
        self.gates = FakeGateBank()
        self.used = False

    def validate(self, path, expected_hash):
        try:
            require(isinstance(expected_hash, str) and re.fullmatch(r'[a-f0-9]{64}', expected_hash))
            raw = read_regular(path)
            require(digest(raw) == expected_hash, 'approval_modified')
            a = json.loads(raw.decode('utf-8'), object_pairs_hook=unique_keys)
            require(set(a) == KEYS and a['scope'] == SCOPE and a['synthetic'] is True and a['approved'] is True)
            require(same_json(a['destination'], DESTINATION), 'approval_destination')
            require(type(a['max_events']) is int and a['max_events'] == 10
                    and same_json(a['run_limits'], dict(total_seconds=300, cleanup_reserve_seconds=60)))
            for key in ('approval_id', 'state_id'):
                require(isinstance(a[key], str) and re.fullmatch(r'[a-f0-9]{64}', a[key]))
            lower, upper = a['not_before'], a['expires_at']
            require(type(lower) in (int, float) and type(upper) in (int, float)
                    and math.isfinite(lower) and math.isfinite(upper) and 0 < upper-lower <= 600)
            require(lower <= self.wall_clock() < upper, 'approval_expired')
            require(set(a['code_sha256']) == set(self.code_files), 'approval_code')
            require(all(digest(read_regular(p)) == a['code_sha256'][n] for n, p in self.code_files.items()), 'approval_code')
            return a
        except Rejected:
            raise
        except Exception:
            raise Rejected('approval_invalid') from None

    def claim(self, name):
        """Consume permanently before arm/capture; failure never removes a claim."""
        try:
            fd = os.open(self.claims / name, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
            try:
                data = b'consumed-fabricated-approval\n'
                require(os.write(fd, data) == len(data), 'claim_failed')
                os.fsync(fd)
            finally:
                os.close(fd)
            # Windows CREATE_NEW/write-through and DACLs are future work.
            if os.name == 'posix':
                parent = os.open(self.claims, os.O_RDONLY | os.O_DIRECTORY)
                try:
                    os.fsync(parent)
                finally:
                    os.close(parent)
        except FileExistsError:
            raise Rejected('approval_reused') from None
        except OSError:
            raise Rejected('claim_failed') from None

    @contextmanager
    def activate(self, path, expected_hash):
        # This object and each durable approval/trial identity are single use.
        require(not self.used, 'approval_reused')
        started = self.clock()  # Validation is part of the 240-second work budget.
        approval = self.validate(path, expected_hash)
        require(self.clock() < started + 240, 'activation_deadline')
        self.claim('approval-' + approval['approval_id'])
        self.claim('trial-' + approval['state_id'])
        self.used = True
        lease = Lease(self, path, expected_hash, approval, started)
        try:
            lease.check()
            self.gates.values = dict.fromkeys(self.gates.values, True)
            yield lease
        finally:
            self.gates.disarm()
            lease.closed = True


class Lease:
    def __init__(self, model, path, expected_hash, approval, started):
        self.model, self.path, self.expected_hash = model, path, expected_hash
        self.approval, self.started = approval, started
        self.closed = False

    def check(self, destination=None):
        try:
            require(not self.closed, 'activation_closed')
            require(self.model.clock() < self.started + 240, 'activation_deadline')
            require(self.model.validate(self.path, self.expected_hash) == self.approval, 'approval_modified')
            require(destination is None or same_json(destination, DESTINATION), 'approval_destination')
        except BaseException:
            self.model.gates.disarm()
            self.closed = True
            raise

    def capture(self, fabricated_callback):
        try:
            self.check()
            self.model.claim('capture-' + self.approval['state_id'])
            result = fabricated_callback()
            self.check()
            return result
        except BaseException:
            self.model.gates.disarm()
            self.closed = True
            raise

    def deliver(self, fabricated_callback, destination):
        self.check(destination)
        result = fabricated_callback()
        self.check(destination)
        return result
