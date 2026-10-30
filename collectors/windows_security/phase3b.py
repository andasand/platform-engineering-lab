"""Synthetic-first collector runner. Native reads and real delivery stay locked."""

import argparse
import json
from pathlib import Path
import time

from .collector import SyntheticReceiver, exclusive_state
from .ssm_transport import ACCOUNT, REGION, INSTANCE, REMOTE_PORT, SsmSender, SsmTunnel
from .windows_events import WindowsEventSource, open_outbox, stage_xml_batch, require_real_approval


def load_synthetic_fixture(path):
    if path.stat().st_size > 1048576:
        raise ValueError('Fixture exceeds 1 MiB')
    fixture = json.loads(path.read_text(encoding='utf-8'))
    if fixture.get('synthetic') is not True or not isinstance(fixture.get('records'), list) or not 1 <= len(fixture['records']) <= 100:
        raise ValueError('Only explicitly marked bounded synthetic fixtures are allowed')
    return fixture


def drain(outbox, sender, deadline=60):
    end = time.monotonic() + deadline
    total = 0
    while time.monotonic() < end:
        total += outbox.flush(sender)
        summary = outbox.summary()
        if set(summary) <= {'acked'}:
            return total
        if summary.get('blocked'):
            raise RuntimeError('Delivery blocked; retained events require review')
        time.sleep(0.5)
    raise RuntimeError('Delivery deadline elapsed; pending events and checkpoint retained')


def bind_delivery(outbox, transport):
    if transport not in ('offline', 'ssm'):
        raise ValueError('Unknown delivery destination')
    destination = 'offline:synthetic-receiver' if transport == 'offline' else ':'.join(('ssm', ACCOUNT, REGION, INSTANCE, str(REMOTE_PORT)))
    with outbox.db:
        outbox.db.execute('CREATE TABLE IF NOT EXISTS delivery_binding (destination TEXT NOT NULL)')
        rows = outbox.db.execute('SELECT destination FROM delivery_binding').fetchall()
        if not rows:
            if outbox.db.execute('SELECT 1 FROM outbox LIMIT 1').fetchone():
                raise ValueError('Unbound historical state requires reconciliation before destination adoption')
            outbox.db.execute('INSERT INTO delivery_binding VALUES (?)', (destination,))
        elif len(rows) != 1 or rows[0][0] != destination:
            raise ValueError('Outbox ACKs belong to another destination; do not reuse offline state for AWS')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source', choices=('synthetic', 'windows'), default='synthetic')
    parser.add_argument('--transport', choices=('offline', 'ssm'), default='offline')
    parser.add_argument('--fixture', type=Path, default=Path(__file__).with_name('fixtures') / 'phase3b.json')
    parser.add_argument('--state-dir', type=Path, default=Path('.collector-state/phase3b'))
    parser.add_argument('--local-port', type=int, default=18002)
    parser.add_argument('--host-alias')
    parser.add_argument('--generation')
    parser.add_argument('--start', choices=('resume', 'oldest'), default='resume')
    args = parser.parse_args()
    if args.source != 'synthetic':
        require_real_approval()  # No Windows calls, state changes or AWS session first.
        if not args.host_alias or not args.generation or args.transport != 'ssm':
            parser.error('Approved native mode requires distinct alias/generation/state and SSM transport')
    fixture = load_synthetic_fixture(args.fixture) if args.source == 'synthetic' else None
    with exclusive_state(args.state_dir) as directory:
        outbox = open_outbox(directory / 'outbox.sqlite3', synthetic=fixture is not None)
        try:
            bind_delivery(outbox, args.transport)
            if fixture is not None:
                staged = stage_xml_batch(outbox, fixture['records'], fixture['host_alias'], fixture['generation'])
            else:
                staged = WindowsEventSource(args.host_alias, args.generation, args.start).capture(outbox)
            if args.transport == 'ssm':
                with SsmTunnel(args.local_port) as tunnel:
                    sent = drain(outbox, SsmSender(tunnel, allow_real=fixture is None))
            else:
                receiver = SyntheticReceiver(directory / 'synthetic-receiver.sqlite3')
                try:
                    sent = drain(outbox, receiver)
                finally:
                    receiver.close()
            print(json.dumps(dict(source=args.source, transport=args.transport, staged=staged,
                                  acknowledged=sent, outbox=outbox.summary(), real_collection_enabled=fixture is None)))
        finally:
            outbox.close()


if __name__ == '__main__':
    main()
