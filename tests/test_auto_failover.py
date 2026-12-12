"""Offline tests: no AWS access, credentials, or GitHub network calls."""
import datetime as dt
import importlib.util
import os
from pathlib import Path
import sys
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
                            RdsWritable=1, ReplicationIoHealthy=1, ReplicationIoError=0)

    def test_healthy(self):
        self.assertEqual(collector.auto_failover_signal(self.healthy), 0)

    def test_transport(self):
        self.assertEqual(collector.auto_failover_signal(dict(self.healthy, RdsSqlHealthy=0,
                         ReplicationIoHealthy=0, ReplicationIoError=2003, RdsWritable=-1)), 1)

    def test_unsafe(self):
        candidate = dict(self.healthy, RdsSqlHealthy=0, ReplicationIoHealthy=0,
                         ReplicationIoError=2003, RdsWritable=-1)
        for key, value in [('ReplicationSqlHealthy', 0), ('Ec2Writable', 1),
                           ('RdsStatusCode', 2), ('ReplicationDirection', 0),
                           ('ReplicationIoError', 1045), ('ReplicationIoError', 0),
                           ('RdsSqlHealthy', -1), ('Ec2SqlHealthy', -1)]:
            with self.subTest(key=key, value=value):
                self.assertEqual(collector.auto_failover_signal(dict(candidate, **{key: value})), -1)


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
