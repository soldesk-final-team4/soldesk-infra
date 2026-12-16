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
        if [[ -s "$TRACE.route" ]]; then
            cat "$TRACE.route"
        else
            echo '{"state":"EC2_PRIMARY","secret_arn":"ec2-app","failover_run_id":"10-1"}'
        fi ;;
    ssm:put-parameter)
        echo "${!#}" > "$TRACE.route"
        jq -r '.state' "$TRACE.route" >> "$TRACE" ;;
    ec2:describe-security-groups)
        rule='[{"IpProtocol":"tcp","FromPort":3306,"ToPort":3306,"UserIdGroupPairs":[{"GroupId":"sg-ec2"}]}]'
        echo "{\"IpPermissions\":$rule,\"IpPermissionsEgress\":$rule}" ;;
    rds:modify-db-instance)
        [[ "$5" == --vpc-security-group-ids && "$7" == --db-parameter-group-name ]]
        echo "$6 $8" > "$TRACE.db"
        echo "$6" >> "$TRACE" ;;
    rds:describe-db-instances)
        sg=sg-recovery pg=pg
        if [[ -s "$TRACE.db" ]]; then read -r sg pg < "$TRACE.db"; fi
        cat <<JSON
{"Engine":"mysql","EngineVersion":"8.4.13","DbiResourceId":"db-original","Endpoint":{"Address":"rds.test"},"MultiAZ":false,
 "DBInstanceStatus":"available","PendingModifiedValues":{},
 "VpcSecurityGroups":[{"VpcSecurityGroupId":"$sg","Status":"active"}],
 "DBParameterGroups":[{"DBParameterGroupName":"$pg","ParameterApplyStatus":"in-sync"}]}
JSON
        ;;
    dynamodb:delete-item) echo disarm >> "$TRACE" ;;
    ssm:send-command)
        if [[ "$*" =~ MODE=(review|review-check|backup|seed)[[:space:]] ]]; then
            [[ "$*" =~ SNAPSHOT_PROOF=[a-f0-9]{64} ]] || exit 2
        fi
        [[ "$*" =~ MODE=([a-z-]+) ]] || exit 2
        echo "${BASH_REMATCH[1]}" >> "$TRACE"
        echo "${BASH_REMATCH[1]}" ;;
    ssm:get-command-invocation)
        if [[ "$4" == status ]]; then
            echo '{"Status":"Success","ResponseCode":0,"StandardOutputContent":"MySQL patches: EC2=8.4.13 RDS=8.4.11\nFailback blocked: verify MySQL patches before review.\nDo not publish raw logs"}'
        elif [[ "$4" == snapshot-check && "${BREAK_AT:-}" == patch-mismatch ]]; then
            echo '{"Status":"Failed","ResponseCode":1,"StandardErrorContent":"ERROR: Patch version mismatch: EC2=8.4.13 RDS=8.4.11. Do not publish raw logs."}'
        elif [[ "$4" == "${BREAK_AT:-}" || ( "$4" == confirm-ro && "${RO_ERROR:-}" == yes ) ]]; then
            echo '{"Status":"Failed","ResponseCode":1,"StandardErrorContent":"simulated failure"}'
        else
            echo '{"Status":"Success","ResponseCode":0,"StandardOutputContent":"OK"}'
        fi ;;
    rds:create-db-snapshot)
        [[ "$6" == "sol-failback-review-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT" ]]
        echo snapshot >> "$TRACE" ;;
    rds:wait)
        echo wait-snapshot >> "$TRACE"
        [[ "${BREAK_AT:-}" != wait-snapshot ]] ;;
    rds:describe-db-snapshots)
        echo "verify-$4" >> "$TRACE"
        [[ "${BREAK_AT:-}" != missing-snapshot ]] || exit 1
        created='2026-12-12T00:00:00Z'
        if [[ "${BREAK_AT:-}" == replaced-snapshot ]] && grep -qx backup "$TRACE"; then
            created='2026-12-12T01:00:00Z'
        fi
        cat <<JSON
{"DBSnapshotIdentifier":"$4","DBSnapshotArn":"arn:test:$4","DbiResourceId":"${RESOURCE:-db-original}",
 "SnapshotType":"${TYPE:-manual}","SnapshotCreateTime":"$created","Engine":"mysql","Status":"${STATUS:-available}"}
JSON
        ;;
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
        for name, content in [('aws', AWS), ('sleep', '#!/bin/bash\n[[ "$1" == 7 ]]\n'),
                              ('terraform', '#!/bin/bash\necho "$OUTPUTS"\n')]:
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
                        GITHUB_ACTOR='requester', AWS_REGION='test',
                        APPROVED_RUN_ID='100-1', RDS_DATA_REVIEWED='true', CONFIRM_FAILBACK='PREPARE')

    def invoke(self, operation='prepare', **env):
        return subprocess.run(['bash', 'db/run-failback.sh', operation],
                              env=dict(self.env, **env), cwd=ROOT, timeout=30,
                              capture_output=True, text=True)

    def events(self):
        return self.trace.read_text().splitlines()

    def test_review_after_snapshot(self):
        result = self.invoke('review', APPROVED_RUN_ID='', CONFIRM_FAILBACK='', RDS_DATA_REVIEWED='false')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.events(), ['disarm', 'guard', 'ro-1', 'snapshot-check', 'snapshot',
                                         'wait-snapshot', 'verify-sol-failback-review-101-1', 'review'])

    def test_no_review_if_snapshot_fails(self):
        result = self.invoke('review', APPROVED_RUN_ID='', CONFIRM_FAILBACK='',
                             RDS_DATA_REVIEWED='false', BREAK_AT='wait-snapshot')
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn('review', self.events())
        self.assertNotIn('ro-0', self.events())

    def test_status_summary_includes_patch_versions_and_hides_secret_arn(self):
        summary = self.trace.with_suffix('.md')
        p = self.invoke('status', RDS_DATA_REVIEWED='false', GITHUB_STEP_SUMMARY=str(summary))
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(self.events(), ['status'])
        self.assertNotIn('ec2-app', p.stdout)
        self.assertIn('State: EC2_PRIMARY', summary.read_text())
        self.assertIn('MySQL patches: EC2=8.4.13 RDS=8.4.11', summary.read_text())
        self.assertIn('Failback blocked', summary.read_text())
        self.assertNotIn('Do not publish', summary.read_text())

    def test_automatic_review_mismatch_no_replacement_or_snapshot(self):
        summary = self.trace.with_suffix('.md')
        result = self.invoke('review', AUTO_SOURCE_RUN_ID='10-1', GITHUB_EVENT_NAME='workflow_run',
                             APPROVED_RUN_ID='', CONFIRM_FAILBACK='', RDS_DATA_REVIEWED='false',
                             BREAK_AT='patch-mismatch', GITHUB_STEP_SUMMARY=str(summary))
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.events(), ['disarm', 'guard', 'ro-1', 'snapshot-check'])
        self.assertIn('EC2 8.4.13, RDS 8.4.11', summary.read_text())
        self.assertNotIn('Do not publish', summary.read_text())

    def test_automatic_review_requires_current_promotion(self):
        opts = dict(GITHUB_EVENT_NAME='workflow_run', APPROVED_RUN_ID='', CONFIRM_FAILBACK='',
                    RDS_DATA_REVIEWED='false')
        stale = self.invoke('review', AUTO_SOURCE_RUN_ID='9-1', **opts)
        self.assertNotEqual(stale.returncode, 0)
        self.assertEqual(self.events(), [])
        current = self.invoke('review', AUTO_SOURCE_RUN_ID='10-1', **opts)
        self.assertEqual(current.returncode, 0, current.stderr)
        self.assertEqual(self.events()[-1], 'review')
        self.assertNotIn('seed', self.events())

    def test_no_snapshot_if_fence_check_fails(self):
        result = self.invoke('review', APPROVED_RUN_ID='', CONFIRM_FAILBACK='',
                             RDS_DATA_REVIEWED='false', BREAK_AT='snapshot-check')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.events()[-1], 'snapshot-check')

    def test_prepare_order(self):
        p = self.invoke()
        self.assertEqual(p.returncode, 0, p.stderr)
        verify = 'verify-sol-failback-review-100-1'
        self.assertEqual(self.events(), ['disarm', 'guard', verify, 'review-check', 'backup', verify,
                                         'ro-0', verify, 'seed', 'ro-1', 'confirm-ro', 'reverse-start'])

    def test_verify_review_is_read_only(self):
        p = self.invoke('verify-review', RDS_DATA_REVIEWED='false', CONFIRM_FAILBACK='')
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(self.events(), ['verify-sol-failback-review-100-1', 'review-check'])

    def test_manual_prepare_with_existing_review(self):
        result = self.invoke(APPROVED_RUN_ID='99000000001-1')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('Seed run ID: 101-1', result.stdout)
        self.assertNotIn('FAILING_BACK', self.events())

    def test_resume_without_reseeding(self):
        result = self.invoke('resume-reverse', CONFIRM_FAILBACK='101-1',
                             RDS_DATA_REVIEWED='false', APPROVED_RUN_ID='')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.events(), ['disarm', 'ro-1', 'reverse-start'])

    def test_manual_cutover_publishes_normal_after_finalize(self):
        result = self.invoke('cutover', CONFIRM_FAILBACK='FAILBACK',
                             RDS_DATA_REVIEWED='false', APPROVED_RUN_ID='101-1')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.events(), ['cutover-check', 'disarm', 'FAILING_BACK', 'fence-and-drain',
                                         'sg-recovery', 'forward-start', 'sg-normal', 'finalize', 'NORMAL'])

    def test_failed_cutover_check_preserves_route(self):
        result = self.invoke('cutover', CONFIRM_FAILBACK='FAILBACK',
                             RDS_DATA_REVIEWED='false', BREAK_AT='cutover-check')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.events(), ['cutover-check'])

    def test_dispatch_guards(self):
        for op, confirm in [('prepare', 'PREPARE'), ('cutover', 'FAILBACK'), ('resume-reverse', '101-1')]:
            for change in [dict(GITHUB_RUN_ATTEMPT='2'), dict(GITHUB_REF='refs/heads/dev'),
                           dict(GITHUB_ACTIONS='false'), dict(GITHUB_EVENT_NAME='workflow_run')]:
                with self.subTest(operation=op, change=change):
                    p = self.invoke(op, CONFIRM_FAILBACK=confirm, **change)
                    self.assertNotEqual(p.returncode, 0)
                    self.assertIn('new manual failback operation', p.stderr)
        self.assertEqual(self.events(), [])

    def test_invalid_inputs_never_change_state(self):
        for op, changes in [('prepare', dict(CONFIRM_FAILBACK='')),
                            ('prepare', dict(APPROVED_RUN_ID='')),
                            ('prepare', dict(RDS_DATA_REVIEWED='false')),
                            ('cutover', dict(CONFIRM_FAILBACK='PREPARE')),
                            ('cutover', dict(CONFIRM_FAILBACK='FAILBACK', APPROVED_RUN_ID='')),
                            ('resume-reverse', dict(CONFIRM_FAILBACK='FAILBACK'))]:
            with self.subTest(operation=op, changes=changes):
                self.assertNotEqual(self.invoke(op, **changes).returncode, 0)
        self.assertEqual(self.events(), [])

    def test_stale_review_stops_before_backup(self):
        p = self.invoke(BREAK_AT='review-check')
        self.assertNotEqual(p.returncode, 0)
        self.assertEqual(self.events(), ['disarm', 'guard', 'verify-sol-failback-review-100-1', 'review-check'])

    def test_snapshot_replacement_detected_before_enabling_writes(self):
        p = self.invoke(BREAK_AT='replaced-snapshot')
        self.assertNotEqual(p.returncode, 0)
        self.assertIn('Snapshot identity changed', p.stderr)
        self.assertIn('backup', self.events())
        self.assertNotIn('ro-0', self.events())

    def test_no_fallback_if_review_snapshot_is_missing_or_invalid(self):
        for changes in [dict(BREAK_AT='missing-snapshot'), dict(RESOURCE='db-wrong'),
                        dict(STATUS='creating'), dict(TYPE='automated')]:
            with self.subTest(changes=changes):
                p = self.invoke(**changes)
                self.assertNotEqual(p.returncode, 0)
                self.assertNotIn('snapshot', self.events())
                self.assertNotIn('backup', self.events())
                self.assertNotIn('ro-0', self.events())

    def test_failed_backup_does_not_open_writes(self):
        p = self.invoke(BREAK_AT='backup')
        self.assertNotEqual(p.returncode, 0)
        self.assertEqual(self.events()[-1], 'backup')
        self.assertNotIn('ro-0', self.events())

    def test_seed_failure_restores_fence_and_remains_failed(self):
        p = self.invoke(BREAK_AT='seed')
        self.assertNotEqual(p.returncode, 0)
        self.assertEqual(self.events()[-5:], ['ro-0', 'verify-sol-failback-review-100-1', 'seed', 'ro-1', 'confirm-ro'])
        self.assertNotIn('UNCONFIRMED', p.stderr)

    def test_failed_restore_reports_unconfirmed(self):
        p = self.invoke(BREAK_AT='seed', RO_ERROR='yes')
        self.assertNotEqual(p.returncode, 0)
        self.assertIn('UNCONFIRMED', p.stderr)
        self.assertNotIn('reverse-start', self.events())
