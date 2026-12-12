"""Run the real runner script with local Terraform and AWS stubs."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]

AWS = r'''#!/bin/bash
set -eu
shift 3 # --region test --no-cli-pager
case "$1:$2" in
    ssm:get-parameter)
        echo '{"state":"EC2_PRIMARY","secret_arn":"ec2-app","failover_run_id":"10-1"}' ;;
    ec2:describe-security-groups)
        rule='[{"IpProtocol":"tcp","FromPort":3306,"ToPort":3306,"UserIdGroupPairs":[{"GroupId":"sg-ec2"}]}]'
        echo "{\"IpPermissions\":$rule,\"IpPermissionsEgress\":$rule}" ;;
    rds:describe-db-instances)
        cat <<'JSON'
{"Engine":"mysql","EngineVersion":"8.4.13","Endpoint":{"Address":"rds.test"},"MultiAZ":false,
 "DBInstanceStatus":"available","PendingModifiedValues":{},
 "VpcSecurityGroups":[{"VpcSecurityGroupId":"sg-recovery","Status":"active"}],
 "DBParameterGroups":[{"DBParameterGroupName":"pg","ParameterApplyStatus":"in-sync"}]}
JSON
        ;;
    dynamodb:delete-item) echo disarm >> "$TRACE" ;;
    ssm:send-command)
        [[ "$*" =~ MODE=([a-z-]+) ]] || exit 2
        echo "${BASH_REMATCH[1]}" >> "$TRACE"
        echo "${BASH_REMATCH[1]}" ;;
    ssm:get-command-invocation)
        if [[ "$4" == "${BREAK_AT:-}" || ( "$4" == confirm-ro && "${RO_ERROR:-}" == yes ) ]]; then
            echo '{"Status":"Failed","ResponseCode":1,"StandardErrorContent":"simulated failure"}'
        else
            echo '{"Status":"Success","ResponseCode":0,"StandardOutputContent":"OK"}'
        fi ;;
    rds:create-db-snapshot) echo snapshot >> "$TRACE" ;;
    rds:wait) echo wait-snapshot >> "$TRACE" ;;
    rds:modify-db-parameter-group)
        [[ "$*" =~ ParameterValue=([01]) ]] || exit 2
        echo "ro-${BASH_REMATCH[1]}" >> "$TRACE" ;;
    *) echo "Unexpected AWS operation $1 $2" >&2; exit 2 ;;
esac
'''


class ControllerTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        directory = Path(tmp.name)
        self.trace = directory / 'trace'
        self.trace.touch()
        for name, content in [('aws', AWS), ('terraform', '#!/bin/bash\necho "$OUTPUTS"\n')]:
            tool = directory / name
            tool.write_text(content)
            tool.chmod(0o700)
        outputs = dict(rds_instance_id='db', rds_address='rds.test',
                       mysql_replica_instance_id='i-test', mysql_replica_private_ip='10.0.0.1',
                       mysql_replica_security_group_id='sg-ec2', rds_app_secret_arn='rds-app',
                       mysql_replica_app_secret_arn='ec2-app', rds_secret_arn='rds',
                       mysql_replication_secret_arn='forward', mysql_reverse_replication_secret_arn='reverse',
                       rds_quarantine_security_group_id='sg-closed', rds_recovery_security_group_id='sg-recovery',
                       security_group_ids={'rds': 'sg-normal'}, rds_recovery_parameter_group_name='pg',
                       db_failover_state_parameter_name='/soldesk/db/failover-state',
                       db_auto_failover_table='test')
        self.env = dict(PATH=f'{directory}:{os.environ["PATH"]}', TRACE=str(self.trace),
                        OUTPUTS=json.dumps({k: {'value': v} for k, v in outputs.items()}),
                        GITHUB_REF='refs/heads/main', GITHUB_RUN_ID='101', GITHUB_ACTIONS='true',
                        GITHUB_RUN_ATTEMPT='1', GITHUB_EVENT_NAME='workflow_dispatch',
                        GITHUB_ACTOR='requester', FAILBACK_APPROVER='admin', AWS_REGION='test',
                        APPROVED_RUN_ID='100-1', RDS_DATA_REVIEWED='true', CONFIRM_FAILBACK='PREPARE')

    def invoke(self, operation='prepare', **env):
        return subprocess.run(['bash', 'db/run-failback.sh', operation],
                              env=dict(self.env, **env), cwd=ROOT, timeout=30,
                              capture_output=True, text=True)

    def events(self):
        return self.trace.read_text().splitlines()

    def test_prepare_order(self):
        p = self.invoke()
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(self.events(), ['disarm', 'guard', 'review-check', 'snapshot', 'wait-snapshot',
                                         'backup', 'ro-0', 'seed', 'ro-1', 'confirm-ro', 'reverse-start'])

    def test_verify_review_is_read_only(self):
        p = self.invoke('verify-review', FAILBACK_APPROVER='', RDS_DATA_REVIEWED='false', CONFIRM_FAILBACK='')
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(self.events(), ['review-check'])

    def test_wrong_approval_never_reaches_aws(self):
        for actor in ('', 'Requester'):
            self.assertNotEqual(self.invoke(FAILBACK_APPROVER=actor).returncode, 0)
        self.assertEqual(self.events(), [])

    def test_stale_review_stops_before_snapshot(self):
        p = self.invoke(BREAK_AT='review-check')
        self.assertNotEqual(p.returncode, 0)
        self.assertEqual(self.events(), ['disarm', 'guard', 'review-check'])

    def test_failed_backup_does_not_open_writes(self):
        p = self.invoke(BREAK_AT='backup')
        self.assertNotEqual(p.returncode, 0)
        self.assertEqual(self.events()[-1], 'backup')
        self.assertNotIn('ro-0', self.events())

    def test_seed_failure_restores_fence_and_remains_failed(self):
        p = self.invoke(BREAK_AT='seed')
        self.assertNotEqual(p.returncode, 0)
        self.assertEqual(self.events()[-4:], ['ro-0', 'seed', 'ro-1', 'confirm-ro'])
        self.assertNotIn('UNCONFIRMED', p.stderr)

    def test_failed_restore_reports_unconfirmed(self):
        p = self.invoke(BREAK_AT='seed', RO_ERROR='yes')
        self.assertNotEqual(p.returncode, 0)
        self.assertIn('UNCONFIRMED', p.stderr)
        self.assertNotIn('reverse-start', self.events())
