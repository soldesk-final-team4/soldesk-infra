#!/usr/bin/env python3
"""Offline demo. Inject 503s only into this temporary loopback server."""
import csv
from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time

from werkzeug.serving import make_server
from werkzeug.wrappers import Response

ROOT = Path(__file__).resolve().parents[2]
HERE = ROOT / 'tests/ha'


def main(work):
    os.environ.update(DEMO_MODE='true', DATABASE_URL='sqlite:///' + str(work / 'test.db'),
                      LOCAL_IMAGE_DIR=str(work / 'images'))
    sys.path.insert(0, str(ROOT / 'was'))
    from app import app
    for cmd in ['init-db', 'seed-demo']:
        result = app.test_cli_runner().invoke(args=[cmd])
        if result.exit_code:
            raise RuntimeError(result.output) from result.exception
    subprocess.run(['openssl', 'req', '-x509', '-nodes', '-newkey', 'rsa:2048',
                    '-subj', '/CN=localhost', '-addext', 'subjectAltName=IP:127.0.0.1',
                    '-days', '1', '-keyout', work / 'key', '-out', work / 'cert'],
                   stderr=subprocess.DEVNULL, check=True)

    def outage(environ, start_response):
        if 6 < time.monotonic() - timer < 15:
            return Response('maintenance', status=503)(environ, start_response)
        return app(environ, start_response)

    server = make_server('127.0.0.1', 0, outage, threaded=True,
                         ssl_context=(str(work / 'cert'), str(work / 'key')))
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    now = datetime.now(timezone.utc)
    env = dict(PATH=os.environ['PATH'], HOME=str(work),
               BASE_URL=f'https://127.0.0.1:{server.server_port}', ACCESS_TOKEN='demo-member',
               TEST_DATE=(now + timedelta(days=4)).date().isoformat(),
               RESTAURANT_ID='1', MENU_ID='1', DURATION='44s',
               SSL_CERT_FILE=str(work / 'cert'), K6_NO_USAGE_REPORT='true', NO_PROXY='127.0.0.1')
    log = work / 'k6.raw'
    timer = time.monotonic()
    try:
        with log.open('w') as f:
            proc = subprocess.run(['k6', 'run', '--quiet', '--log-format', 'raw', HERE / 'reservations.js'],
                                  env=env, stderr=f, timeout=90)
        if proc.returncode:
            raise RuntimeError(log.read_text()[-1200:])
    finally:
        server.shutdown()
        server.server_close()
        thread.join()
    with (work / 'snapshot.tsv').open('w') as f, sqlite3.connect(work / 'test.db') as db:
        out = csv.writer(f, delimiter='\t')
        cols = 'id restaurant_id menu_id visit_date visit_time guests unit_price status'.split()
        out.writerow(cols)
        out.writerows(db.execute('SELECT ' + ','.join(cols) + ' FROM reservations'))
    report = json.loads(subprocess.check_output(
        [sys.executable, HERE / 'reconcile.py', log, work / 'snapshot.tsv',
         '--t0', (now + timedelta(seconds=6)).isoformat()]))
    print(json.dumps(report, indent=2))
    if not all(r['result'] == 'three_successes_after_last_failure' for r in report['recovery'].values()):
        raise RuntimeError('Expected an observed failure followed by three successes per probe.')
    print('PASS: local WAS, simulated 503, k6 and reconciliation. No AWS timing measured.')


if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as tmp:
        main(Path(tmp))
