"""Local tests: mock GitHub responses; never contact AWS or GitHub."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
VERIFY = ROOT / 'db/verify-failback-approval.sh'


class ApprovalTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = Path(self.tmp.name)
        gh = self.dir / 'gh'
        gh.write_text('''#!/usr/bin/env python3
import json, os, sys
path = sys.argv[-1]
if '/environments/' in path: key = 'CONFIG'
elif '/approvals' in path: key = 'HISTORY'
elif '/collaborators/' in path: key = 'PERMISSION'
elif path.startswith('users/'): key = 'ACTOR'
else: sys.exit(1)
print(os.environ[key])
''')
        gh.chmod(0o755)
        self.config = {'id': 91, 'protection_rules': [{
            'type': 'required_reviewers', 'prevent_self_review': True,
            'reviewers': [{'type': 'User', 'reviewer': {'id': 7}},
                          {'type': 'User', 'reviewer': {'id': 8}}]}]}
        self.history = [{'state': 'approved', 'environments': [{'id': 91}],
                         'user': {'type': 'User', 'id': 8, 'login': 'reviewer-admin'}}]
        self.env = dict(os.environ, PATH=f'{self.dir}:{os.environ["PATH"]}',
                        GH_TOKEN='mock', GITHUB_REPOSITORY='org/repo',
                        GITHUB_REF='refs/heads/main', GITHUB_EVENT_NAME='workflow_dispatch',
                        GITHUB_RUN_ATTEMPT='1', GITHUB_RUN_ID='123',
                        GITHUB_ACTOR='requester', GITHUB_TRIGGERING_ACTOR='requester',
                        ACTOR='{"id":7}', PERMISSION='{"permission":"admin"}')

    def run_check(self, mode='approval'):
        return subprocess.run(['bash', str(VERIFY), mode], env=dict(
            self.env, CONFIG=json.dumps(self.config), HISTORY=json.dumps(self.history)),
            capture_output=True, text=True)

    def assert_blocked(self):
        result = self.run_check()
        self.assertNotEqual(result.returncode, 0, result.stdout)

    def test_approved_by_admin(self):
        result = self.run_check()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), 'reviewer-admin')

    def test_valid_config(self):
        result = self.run_check('config')
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_no_approval(self):
        self.history = []
        self.assert_blocked()

    def test_wrong_environment(self):
        self.history[0]['environments'][0]['id'] = 92
        self.assert_blocked()

    def test_self_approval(self):
        self.history[0]['user']['id'] = 7
        self.assert_blocked()

    def test_not_designated(self):
        self.history[0]['user']['id'] = 9
        self.assert_blocked()

    def test_non_admin(self):
        self.env['PERMISSION'] = '{"permission":"write"}'
        self.assert_blocked()

    def test_no_required_reviewers(self):
        self.config['protection_rules'] = []
        self.assert_blocked()

    def test_self_review_enabled(self):
        self.config['protection_rules'][0]['prevent_self_review'] = False
        self.assert_blocked()

    def test_rejected(self):
        self.history.append(dict(self.history[0], state='rejected'))
        self.assert_blocked()

    def test_rerun(self):
        self.env['GITHUB_RUN_ATTEMPT'] = '2'
        self.assert_blocked()

    def test_wrong_branch(self):
        self.env['GITHUB_REF'] = 'refs/heads/develop'
        self.assert_blocked()


class EvidenceTests(unittest.TestCase):
    digest = 'a' * 64
    # The supplied error. These are synthetic event rows; no AWS data is read.
    old = 'mysql-bin-changelog.000466'
    new = 'mysql-bin-changelog.000467'
    marker = f'48992816069-1 uuid {old} 545 {digest}'
    rotate = f'{old}\t545\tRotate\t1\t602\t{new};pos=4'
    header = f'{new}\t4\tFormat_desc\t1\t127\t8.4\n{new}\t127\tPrevious_gtids\t1\t158\t'

    def run_evidence(self, marker=marker, approved='48992816069-1', file=old,
                     pos='545', seed='999-1', mode='review', digest=digest,
                     old_events=rotate, new_events=header, uuid='uuid'):
        source = (ROOT / 'db/failback-mysql.sh').read_text()
        functions = source[source.index('verify_log_interval() {'):source.index('case "$MODE" in')]
        with tempfile.TemporaryDirectory() as tmp:
            review = Path(tmp) / 'review'
            review.write_text(marker + '\n')
            seedfile = Path(tmp) / 'seed'
            seedfile.write_text(seed + '\n')
            code = '''set -euo pipefail
fail() { echo "$*" >&2; exit 1; }
read_coord() { LOG_FILE=$MOCK_FILE; LOG_POS=$MOCK_POS; }
rds_val() { echo "$RDS_UUID"; }
check_schema() { :; }
review_digest() { echo "$DIGEST"; }
rds_mysql() {
    case "$*" in
        *"000466' FROM 545 LIMIT 4;"*) echo "$OLD_EVENTS" ;;
        *"000467' FROM 4 LIMIT 4;"*) echo "$NEW_EVENTS" ;;
        *) exit 1 ;;
    esac
}
LOG_FILE=ec2-baseline; LOG_POS=1234
''' + functions + ('\ncheck_review_evidence\n[[ "$LOG_FILE" == ec2-baseline && "$LOG_POS" == 1234 ]]' if mode == 'review' else '\ncheck_seed_approval')
            return subprocess.run(['bash', '-c', code], env=dict(os.environ,
                REVIEW_MARKER=str(review), MARKER=str(seedfile), APPROVED_RUN_ID=approved,
                RDS_UUID=uuid, MOCK_POS=pos, MOCK_FILE=file, DIGEST=digest,
                OLD_EVENTS=old_events, NEW_EVENTS=new_events), capture_output=True, text=True)

    def test_review_matches_and_does_not_overwrite_seed_coord(self):
        result = self.run_evidence()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_rotation_only_with_unchanged_digest(self):
        result = self.run_evidence(file=self.new, pos='158')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('metadata-only', result.stdout)

    def test_reject_stale_or_malformed_evidence(self):
        for changes in (dict(approved='124-1'), dict(uuid='other'), dict(pos='546'),
                        dict(pos='544'), dict(marker=self.marker.rsplit(' ', 1)[0]),
                        dict(marker=self.marker + '\ncorrupt'), dict(digest='b' * 64),
                        dict(marker=self.marker.replace('545', '0'))):
            with self.subTest(changes=changes):
                self.assertNotEqual(self.run_evidence(**changes).returncode, 0)

    def test_fail_closed_on_unverified_rotation(self):
        for changes in (dict(old_events=''), dict(new_events=''), dict(pos='159'),
                        dict(file='mysql-bin-changelog.000465'), dict(file='other.000467'),
                        dict(file='mysql-bin-changelog.000468'), dict(digest='b' * 64),
                        dict(old_events=self.rotate.replace('000467;', '000468;')),
                        dict(new_events=self.header.replace('\t127\tPrevious', '\t128\tPrevious')),
                        dict(new_events=self.header.replace('Previous_gtids', 'Unknown'))):
            with self.subTest(changes=changes):
                result = self.run_evidence(**dict(dict(file=self.new, pos='158'), **changes))
                self.assertNotEqual(result.returncode, 0, result.stdout)

    def test_data_events_block_even_when_final_digest_matches(self):
        for kind in ('Write_rows', 'Update_rows', 'Delete_rows', 'Query', 'Table_map', 'Gtid', 'Xid'):
            with self.subTest(kind=kind):
                result = self.run_evidence(file=self.new, pos='158',
                    old_events=f'{self.old}\t545\t{kind}\t1\t610\tPRIVATE_ROW')
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn('PRIVATE_ROW', result.stderr + result.stdout)

    def test_seed_matches(self):
        self.assertEqual(self.run_evidence(approved='999-1', mode='seed').returncode, 0)

    def test_wrong_seed(self):
        self.assertNotEqual(self.run_evidence(approved='998-1', mode='seed').returncode, 0)


if __name__ == '__main__':
    unittest.main()
