"""Offline tests for EC2 collector installation and read-only STEP5 inspection."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
AWS = r'''#!/bin/bash
set -eu
shift 3   # --region, region, --no-cli-pager
echo "$1:$2" >> "$TRACE"
case "$1:$2" in
    ssm:send-command)
        [[ "$4" == i-test && "$7" == --parameters ]]
        jq -r '.commands[0]' <<< "$8" > "$STUB_SSM_PATH"
        echo command ;;
    ssm:get-command-invocation)
        echo '{"Status":"Success","StandardOutputContent":"OK"}' ;;
    ssm:get-parameter)
        if [[ -n "$PROMOTED" ]]; then echo '{"state":"EC2_PRIMARY","secret_arn":"PRIVATE_EC2_APP","failover_run_id":"101-1"}'; exit 0; fi
        echo '{"state":"NORMAL","secret_arn":"PRIVATE_RDS_APP"}' ;;
    dynamodb:get-item)
        [[ -z "$PROMOTED" ]] || exit 0
        echo '{"Item":{"status":{"S":"DISPATCHED"},"replica_id":{"S":"i-test"},"dispatch_id":{"S":"request-id"}}}' ;;
    rds:describe-db-instances)
        echo '{"DBInstanceStatus":"available","PendingModifiedValues":{},"VpcSecurityGroups":[{"Status":"active","VpcSecurityGroupId":"sg-2222"}]}' ;;
    cloudwatch:get-metric-statistics)
        [[ "$*" == *"Name=ReplicaInstanceId,Value=i-test"* ]]
        echo '{"Datapoints":[{"Timestamp":"2026-12-13T03:19:00Z","Minimum":-1,"Maximum":-1,"SampleCount":1}]}' ;;
    *) exit 9 ;;
esac
'''


class Step5ScriptTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.directory = Path(tmp.name)
        self.remote = self.directory / 'remote'
        self.trace = self.directory / 'trace'
        self.outputs = dict(mysql_replica_instance_id='i-test', rds_instance_id='db-test',
                            rds_address='db.test', rds_secret_arn='rds-admin',
                            security_group_ids={'rds': 'sg-1111'}, rds_quarantine_security_group_id='sg-2222',
                            rds_recovery_security_group_id='sg-3333', db_auto_failover_table='test',
                            db_failover_state_parameter_name='/test',
                            rds_app_secret_arn='PRIVATE_RDS_APP', mysql_replica_app_secret_arn='PRIVATE_EC2_APP')
        for name, script in [('terraform', '#!/bin/bash\necho "$OUTPUTS"\n'), ('aws', AWS)]:
            path = self.directory / name
            path.write_text(script)
            path.chmod(0o700)

    def invoke(self, script, promoted=''):
        env = dict(PATH=f'{self.directory}:{os.environ["PATH"]}', TRACE=str(self.trace),
                   STUB_SSM_PATH=str(self.remote), AWS_REGION='test', PROMOTED=promoted,
                   OUTPUTS=json.dumps({k: {'value': v} for k, v in self.outputs.items()}))
        return subprocess.run(['bash', 'db/' + script], env=env, cwd=ROOT,
                              capture_output=True, text=True, timeout=10)

    def test_installer_transfers_sg_and_exact_python(self):
        result = self.invoke('install-db-monitoring.sh')
        self.assertEqual(result.returncode, 0, result.stderr)
        command = self.remote.read_text()
        self.assertIn('RDS_NORMAL_SG=sg-1111\nRDS_QUARANTINE_SG=sg-2222\n', command)
        self.assertIn('REPLICA_ID=i-test\n', command)
        self.assertIn('OnCalendar=*-*-* *:*:00', command)
        uploaded = command.split("<<'COLLECTOR_PY'\n")[1].split('\nCOLLECTOR_PY\n')[0] + '\n'
        self.assertEqual(uploaded, (ROOT / 'db/collect-db-metrics.py').read_text())
        subprocess.run(['bash', '-n', str(self.remote)], check=True)

    def test_bad_sg_never_sent(self):
        for sg in ('', 'sg-1111', 'sg-2222\nOTHER=bad'):
            self.outputs['rds_quarantine_security_group_id'] = sg
            self.assertNotEqual(self.invoke('install-db-monitoring.sh').returncode, 0)
            self.assertFalse(self.trace.exists())

    def test_optional_automation_disabled(self):
        self.outputs.pop('db_auto_failover_table')
        self.outputs.pop('rds_quarantine_security_group_id')
        result = self.invoke('install-db-monitoring.sh')
        self.assertEqual(result.returncode, 0, result.stderr)
        command = self.remote.read_text().split("<<'COLLECTOR_ENV'\n")[1].split('\nCOLLECTOR_ENV')[0]
        self.assertNotIn('REPLICA_ID=', command)
        self.assertNotIn('RDS_QUARANTINE_SG=', command)

    def test_status_only_reads(self):
        result = self.invoke('step5-status.sh')
        self.assertEqual(result.returncode, 0, result.stderr)
        for part in ('DISPATCHED', 'NORMAL', 'QUARANTINE', 'request-id', '\t-1\t-1\t1'):
            self.assertIn(part, result.stdout)
        self.assertNotIn('PRIVATE_', result.stdout + result.stderr)
        self.assertEqual(self.trace.read_text().splitlines(),
                         ['ssm:get-parameter', 'dynamodb:get-item', 'rds:describe-db-instances',
                          'cloudwatch:get-metric-statistics'])

    def test_status_after_promotion_without_control_item(self):
        result = self.invoke('step5-status.sh', promoted='yes')
        self.assertEqual(result.returncode, 0, result.stderr)
        for part in ('EC2_PRIMARY', '"route": "EC2"', '101-1', 'ABSENT'):
            self.assertIn(part, result.stdout)
        self.assertNotIn('PRIVATE_', result.stdout + result.stderr)
