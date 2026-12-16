"""Reservation checks with MySQL DECIMAL values and injected outage samples."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

RECONCILE = Path(__file__).parent / 'ha' / 'reconcile.py'
HEADER = 'id\trestaurant_id\tmenu_id\tvisit_date\tvisit_time\tguests\tunit_price\tstatus\n'
ROW = '7\t1\t2\t2027-02-15\t11:00\t2\t12000.00\tPENDING\n'
T0 = '2027-02-10T00:00:10Z'


def sample(kind, second, ok=True):
    when = f'2027-02-10T00:00:{second:02d}Z'
    return dict(kind=kind, start=when, end=when, code=201 if ok else 503, ok=ok,
                restaurant_id=1, menu_id=2, visit_date='2027-02-15', visit_time='11:00',
                guests=second, id=7, unit_price='12000.00', expected_status='PENDING')


class ReservationTests(unittest.TestCase):
    def run_check(self, rows=ROW, samples=None, t0=None):
        if samples is None:
            samples = [sample('write', 2)]
        with tempfile.TemporaryDirectory() as parent:
            log, snapshot = Path(parent) / 'log', Path(parent) / 'snapshot'
            lines = ['HA_EVENT ' + json.dumps(e) for e in samples]
            lines[0] = json.dumps({'msg': lines[0]})
            log.write_text('\n'.join(lines))
            snapshot.write_text(HEADER + rows)
            p = subprocess.run([sys.executable, str(RECONCILE), str(log), str(snapshot)]
                               + (['--t0', t0] if t0 else []), text=True, capture_output=True)
            self.assertTrue(p.stdout, p.stderr)
            return p.returncode, json.loads(p.stdout)

    def test_decimal_string_and_number(self):
        for value in (12000, '12000.00'):
            code, report = self.run_check(samples=[dict(sample('write', 2), unit_price=value)])
            self.assertEqual(code, 0, report)

    def test_missing_wrong_price_and_duplicate(self):
        for data, field in [('', 'missing_ack'), (ROW.replace('12000.00', '12000.01'), 'mismatched_ack'),
                            (ROW + ROW, 'duplicate_keys')]:
            code, report = self.run_check(rows=data)
            self.assertEqual(code, 1)
            self.assertEqual(len(report[field]), 1)

    def test_no_success_is_inconclusive(self):
        code, report = self.run_check(rows='', samples=[sample('write', 2, False)])
        self.assertEqual(code, 2)
        self.assertTrue(report['incomplete'])

    def test_limited_recovery_sample(self):
        code, report = self.run_check(t0=T0)
        self.assertEqual(code, 2)
        self.assertEqual(report['recovery']['write']['result'], 'no_samples')

    def test_recovery_requires_three_successes(self):
        for n in [2, 3]:
            samples = [sample('write', 2)]
            rows = ROW
            for kind in ('ready', 'read', 'write'):
                samples.append(sample(kind, 10, False))
                for i in range(n):
                    samples.append(dict(sample(kind, 11+i), guests=3+i, id=8+i))
                    if kind == 'write':
                        rows += ROW.replace('7\t1', f'{8+i}\t1').replace('00\t2\t12000', f'00\t{3+i}\t12000')
            code, report = self.run_check(rows=rows, samples=samples, t0=T0)
            self.assertEqual(code, 2 if n == 2 else 0, report)
            if n == 3:
                self.assertEqual(report['recovery']['write']['fault_to_recovery_seconds'], 1)
                self.assertEqual(report['sampled_affected_ack_window_seconds'], 0)
