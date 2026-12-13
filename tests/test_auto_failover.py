"""Offline tests: no AWS access, credentials, or GitHub network calls."""
import datetime as dt
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import types
import unittest
from unittest.mock import Mock, patch

ROOT = Path(__file__).resolve().parents[1]


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, ROOT / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class FakeClientError(Exception):
    def __init__(self, code):
        self.response = {'Error': {'Code': code}}


# Lambda supplies boto3 in its runtime; CI need not install it to run these tests.
with patch.dict(os.environ, {'CONTROL_TABLE': 'test', 'REPLICA_ID': 'i-test'}), \
        patch.dict(sys.modules, {'boto3': types.SimpleNamespace(client=lambda _: Mock()),
                                 'botocore.exceptions': types.SimpleNamespace(ClientError=FakeClientError)}):
    handler = load('detector', 'functions/db_auto_failover/handler.py')
collector = load('collector', 'db/collect-db-metrics.py')


class SignalTests(unittest.TestCase):
    def setUp(self):
        self.healthy = dict(ReplicationDirection=1, RdsStatusCode=1, Ec2ContainerRunning=1,
                            Ec2SqlHealthy=1, Ec2Writable=0, ReplicationChannel=1,
                            ReplicationSqlHealthy=1, ReplicationSqlError=0, RdsSqlHealthy=1,
                            RdsWritable=1, ReplicationIoHealthy=1, ReplicationIoError=0,
                            RdsQuarantined=0, RdsProbeError=0, ReplicaVerified=1,
                            ReplicationIoConnecting=0)
        self.outage = dict(self.healthy, RdsSqlHealthy=0, RdsProbeError=2003, RdsWritable=-1,
                           RdsQuarantined=1)

    def test_healthy(self):
        self.assertEqual(collector.auto_failover_signal(self.healthy), 0)

    def test_transport(self):
        for errno in collector.TRANSPORT_ERRORS:
            self.assertEqual(collector.auto_failover_signal(dict(self.outage, RdsQuarantined=0,
                             ReplicationIoConnecting=1, ReplicationIoHealthy=0, ReplicationIoError=errno)), 1)

    def test_tracked_connection_and_reconnect_without_errno(self):
        for healthy in (0, 1):
            case = dict(self.outage, ReplicationIoHealthy=healthy, ReplicationIoConnecting=1-healthy)
            self.assertEqual(collector.auto_failover_signal(case), 1)
            for sg in (0, -1, None):
                self.assertEqual(collector.auto_failover_signal(dict(case, RdsQuarantined=sg)), -1)

    def test_quarantine_alone_or_unsafe_replica_never_counts(self):
        self.assertEqual(collector.auto_failover_signal(dict(self.healthy, RdsQuarantined=1)), -1)
        for key, value in [('RdsProbeError', 0), ('RdsProbeError', -1), ('RdsProbeError', 1045),
                           ('RdsProbeError', 2026), ('RdsProbeError', 2005), ('ReplicaVerified', 0),
                           ('ReplicationIoHealthy', 0), ('ReplicationIoError', 1236),
                           ('ReplicationSqlError', 100), ('ReplicationDirection', 2),
                           ('RdsStatusCode', 0), ('Ec2Writable', 1), ('ReplicationChannel', 0)]:
            with self.subTest(key=key, value=value):
                self.assertEqual(collector.auto_failover_signal(dict(self.outage, **{key: value})), -1)

    def test_unsafe(self):
        candidate = dict(self.outage, RdsQuarantined=0, ReplicationIoHealthy=0,
                         ReplicationIoConnecting=1, ReplicationIoError=2003)
        for key, value in [('ReplicationSqlHealthy', 0), ('Ec2Writable', 1),
                           ('RdsStatusCode', 2), ('ReplicationDirection', 0),
                           ('ReplicationIoError', 1045), ('ReplicationIoError', 0),
                           ('RdsSqlHealthy', -1), ('Ec2SqlHealthy', -1)]:
            with self.subTest(key=key, value=value):
                self.assertEqual(collector.auto_failover_signal(dict(candidate, **{key: value})), -1)


class CollectorTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name)
        (self.base / 'replication-complete').write_text('source-uuid\n')
        self.env = dict(RDS_ID='db-test', RDS_HOST='db.test', RDS_SECRET_ARN='secret-id',
                        RDS_NORMAL_SG='sg-001', RDS_QUARANTINE_SG='sg-002', REPLICA_ID='i-test')
        self.group = dict(VpcSecurityGroupId='sg-002', Status='active')
        self.db = dict(DBInstanceIdentifier='db-test', Endpoint=dict(Address='db.test', Port=3306),
                       DBInstanceStatus='available', PendingModifiedValues={}, VpcSecurityGroups=[self.group])
        self.status = """*************************** 1. row ***************************
           Source_Host: db.test
           Source_Port: 3306
           Source_UUID: source-uuid
           Source_User: soldining_repl
           Replicate_Wild_Do_Table: soldining.%
           Replica_IO_Running: Yes
           Replica_SQL_Running: Yes
           Last_IO_Errno: 0
           Last_SQL_Errno: 0
           Seconds_Behind_Source: 0"""

    def test_wrong_or_unstable_configuration(self):
        with patch.dict(os.environ, self.env):
            for change in [dict(DBInstanceIdentifier='wrong'), dict(Endpoint={}), dict(VpcSecurityGroups=[]),
                           dict(PendingModifiedValues={'EngineVersion': 'next'}),
                           dict(VpcSecurityGroups=[dict(self.group, Status='adding')]),
                           dict(VpcSecurityGroups=[self.group, self.group]),
                           dict(VpcSecurityGroups=[dict(self.group, VpcSecurityGroupId='sg-999')])]:
                self.assertEqual(collector.rds_quarantined(dict(self.db, **change)), -1)
            with patch.dict(os.environ, RDS_QUARANTINE_SG=''):
                self.assertEqual(collector.rds_quarantined(self.db), -1)

    def test_mysql_error_handling(self):
        for rc, text, expected in [(1, 'ERROR 2003 (HY000): timeout', 2003),
                                   (1, 'ERROR 1045 (28000): denied', 1045),
                                   (1, 'ERROR 2026 (HY000): TLS', 2026),
                                   (125, 'ERROR 2003 (HY000): docker failed', -1),
                                   (1, 'unexpected failure', -1)]:
            with patch.object(collector.subprocess, 'run', return_value=Mock(returncode=rc, stderr=text)):
                self.assertEqual(collector.mysql_probe([], ''), (None, expected))
        with patch.object(collector.subprocess, 'run', side_effect=subprocess.TimeoutExpired([], 12)):
            self.assertEqual(collector.mysql_probe([], ''), (None, -1))

    def sample(self, state='NORMAL', status=None, rc=1, error=2003, flags='1\t1'):
        sent = []

        def aws(service, op, *args):
            if service == 'ssm':
                return json.dumps(dict(state=state))
            if service == 'rds':
                return json.dumps(self.db)
            if service == 'secretsmanager':
                return '{"username":"test","password":"PRIVATE"}'
            if service == 'cloudwatch':
                sent.extend(json.loads(args[args.index('--metric-data') + 1]))
                return ''
            raise AssertionError(service)

        def local(args, **kwargs):
            if args[1] == 'inspect':
                return 'true'
            if args[-1] == collector.READ_ONLY_QUERY:
                return flags
            if args[-1] == collector.REPLICA_QUERY:
                return status if status is not None else self.status
            raise AssertionError(args)

        process = Mock(returncode=rc, stdout='0\t0\n', stderr=f'ERROR {error} (HY000): PRIVATE')
        with patch.dict(os.environ, self.env), patch.object(collector, 'BASE', self.base), \
                patch.object(collector, 'aws', side_effect=aws), patch.object(collector, 'run', side_effect=local), \
                patch.object(collector.subprocess, 'run', return_value=process) as mysql, \
                patch('sys.stdout', new_callable=io.StringIO) as logged:
            collector.main()
            self.assertNotIn('PRIVATE', logged.getvalue() + str(sent) + str(mysql.call_args.args))
            self.assertEqual(len(sent), len(collector.NAMES)+2)
            self.assertEqual(sent[-1]['MetricName'], 'AutoFailoverSignal')
            self.assertEqual(sent[-1]['Dimensions'], [{'Name': 'ReplicaInstanceId', 'Value': 'i-test'}])
            self.assertEqual(sent[-1]['Value'], json.loads(logged.getvalue())['AutoFailoverSignal'])
            return sent[-1]['Value']

    def test_step5_from_probe_to_cloudwatch(self):
        self.group['VpcSecurityGroupId'] = 'sg-001'
        self.assertEqual(self.sample(rc=0), 0)
        self.assertEqual(self.sample(), -1)
        self.group['VpcSecurityGroupId'] = 'sg-002'
        self.assertEqual(self.sample(), 1)
        self.assertEqual(self.sample(status=self.status.replace('IO_Running: Yes', 'IO_Running: Connecting')), 1)
        self.assertEqual(self.sample(rc=0), -1)

    def test_step5_unsafe_samples(self):
        for case in [dict(state='FAILING_OVER'), dict(flags='1\t0'), dict(error=1045),
                     dict(status=self.status.replace('IO_Running: Yes', 'IO_Running: No')),
                     dict(status=self.status.replace('source-uuid', 'another')),
                     dict(status=self.status.replace('db.test', 'other.test')),
                     dict(status=self.status + '\n' + self.status), dict(status='')]:
            with self.subTest(case=case):
                self.assertEqual(self.sample(**case), -1)
        (self.base / 'promotion-started').touch()
        self.assertEqual(self.sample(), -1)


class DetectorTests(unittest.TestCase):
    now = 1800000000

    def points(self, offsets, values):
        return [dict(Timestamp=dt.datetime.fromtimestamp(self.now - t, dt.timezone.utc),
                     Minimum=v, Maximum=v) for t, v in zip(offsets, values)]

    def test_recent_and_missing(self):
        with patch.object(handler, 'CW') as cw:
            for offsets, values, expected in [([60, 120, 240], [1, 1, 1], True),
                                              ([60, 120], [1, 1], False),
                                              ([60, 120, 240], [1, 0, 1], False),
                                              ([240, 300, 360], [1, 1, 1], False),
                                              ([60, 300, 360], [1, 1, 1], False)]:
                cw.get_metric_statistics.return_value = {'Datapoints': self.points(offsets, values)}
                self.assertEqual(handler.recent_signal(self.now - 480, self.now, 1, 3), expected)
            cw.get_metric_statistics.return_value = {'Datapoints': self.points([60, 120, 240], [1, 1, 1])}
            self.assertFalse(handler.recent_signal(self.now - 180, self.now, 1, 3))
            p = self.points([60, 120, 240], [1, 1, 1]); p[0]['Minimum'] = 0
            cw.get_metric_statistics.return_value = {'Datapoints': p}
            self.assertFalse(handler.recent_signal(self.now - 480, self.now, 1, 3))

    def item(self, status):
        return dict(status={'S': status}, replica_id={'S': 'i-test'}, generation={'S': 'g'},
                    armed_after={'N': str(self.now - 480)})

    def test_disabled_and_unfenceable(self):
        with patch.object(handler, 'control', return_value={}), patch.object(handler, 'dispatch') as call:
            self.assertEqual(handler.lambda_handler({}, None)['result'], 'disabled-or-consumed')
            call.assert_not_called()
        with patch.object(handler, 'control', return_value=self.item('READY')), \
                patch.object(handler, 'normal_and_fenceable', return_value=False), \
                patch.object(handler, 'dispatch') as call:
            self.assertEqual(handler.lambda_handler({}, None)['result'], 'not-normal-or-not-fenceable')
            call.assert_not_called()

    def test_healthy_baseline(self):
        with patch.object(handler, 'control', return_value=self.item('ARMED')), \
                patch.object(handler, 'normal_and_fenceable', return_value=True), \
                patch.object(handler, 'recent_signal', return_value=True), \
                patch.object(handler, 'transition') as transition, patch.object(handler, 'dispatch') as call:
            handler.lambda_handler({}, None)
            transition.assert_called_once_with('ARMED', 'READY', 'g')
            call.assert_not_called()

    def test_step5_signal_sequence_claimed_only_once(self):
        item = self.item('ARMED')
        now = [self.now]
        samples = []

        def claim(old, new, generation, extra=None):
            self.assertEqual(item['status']['S'], old)
            self.assertEqual(item['generation']['S'], generation)
            item['status']['S'] = new
            if extra:
                item['dispatch_id'] = extra[':d']
            return True

        def tick(signal):
            now[0] += 60
            samples.append(dict(Timestamp=dt.datetime.fromtimestamp(now[0]-45, dt.timezone.utc),
                                Minimum=signal, Maximum=signal))
            return handler.evaluate()['result']

        with patch.object(handler, 'control', return_value=item), \
                patch.object(handler, 'normal_and_fenceable', return_value=True), \
                patch.object(handler, 'transition', side_effect=claim), \
                patch.object(handler.time, 'time', side_effect=lambda: now[0]), \
                patch.object(handler, 'CW') as cw, patch.object(handler, 'SECRETS') as secrets, \
                patch.object(handler, 'dispatch') as dispatch, patch.dict(os.environ, TOKEN_SECRET_ARN='test'):
            cw.get_metric_statistics.return_value = {'Datapoints': samples}
            secrets.get_secret_value.return_value = {'SecretString': 'dummy'}
            self.assertEqual(tick(0), 'awaiting-healthy-baseline')
            self.assertEqual(tick(0), 'healthy-baseline-observed')
            for value in (1, 1, -1, 1, 1):
                self.assertEqual(tick(value), 'no-confirmed-candidate')
            dispatch.assert_not_called()
            self.assertEqual(tick(1), 'dispatched')
            self.assertEqual(tick(1), 'disabled-or-consumed')
            dispatch.assert_called_once_with('dummy', item['dispatch_id']['S'])

    def test_duplicate_claim_rejected(self):
        with patch.object(handler, 'control', return_value=self.item('READY')), \
                patch.object(handler, 'normal_and_fenceable', return_value=True), \
                patch.object(handler, 'recent_signal', return_value=True), \
                patch.object(handler, 'transition', return_value=False), \
                patch.object(handler, 'SECRETS') as secrets, patch.object(handler, 'dispatch') as call, \
                patch.dict(os.environ, {'TOKEN_SECRET_ARN': 'test'}):
            secrets.get_secret_value.return_value = {'SecretString': 'dummy-token'}
            self.assertEqual(handler.lambda_handler({}, None)['result'], 'control-changed')
            call.assert_not_called()

    def test_dispatch_once_and_ambiguous_failure(self):
        dispatched = self.item('DISPATCHED'); dispatched['dispatch_id'] = {'S': 'test-id'}
        for fail in (False, True):
            with self.subTest(fail=fail), patch.object(handler, 'control', side_effect=[self.item('READY'), dispatched]), \
                    patch.object(handler, 'normal_and_fenceable', return_value=True), \
                    patch.object(handler, 'recent_signal', return_value=True), \
                    patch.object(handler, 'transition', return_value=True) as transition, \
                    patch.object(handler, 'SECRETS') as secrets, patch.object(handler, 'dispatch') as call, \
                    patch.object(handler.uuid, 'uuid4', return_value='test-id'), \
                    patch.dict(os.environ, {'TOKEN_SECRET_ARN': 'test'}):
                secrets.get_secret_value.return_value = {'SecretString': 'dummy-token'}
                if fail:
                    call.side_effect = TimeoutError()
                    with self.assertRaises(RuntimeError):
                        handler.lambda_handler({}, None)
                    transition.assert_called_with('DISPATCHED', 'DISPATCH_FAILED', 'g')
                else:
                    self.assertEqual(handler.lambda_handler({}, None)['result'], 'dispatched')
                call.assert_called_once_with('dummy-token', 'test-id')

    def test_atomic_condition_conflict(self):
        with patch.object(handler, 'DDB') as ddb:
            ddb.update_item.side_effect = FakeClientError('ConditionalCheckFailedException')
            self.assertFalse(handler.transition('READY', 'DISPATCHED', 'g'))


if __name__ == '__main__':
    unittest.main()
