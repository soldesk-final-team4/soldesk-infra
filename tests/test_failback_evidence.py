"""Check local review evidence and seed IDs without connecting to a database."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class EvidenceTests(unittest.TestCase):
    digest = 'a' * 64
    proof = 'c' * 64
    # The supplied error. These are synthetic event rows; no AWS data is read.
    old = 'mysql-bin-changelog.000466'
    new = 'mysql-bin-changelog.000467'
    marker = f'48992816069-1 uuid {old} 545 {digest} {proof}'
    rotate = f'{old}\t545\tRotate\t1\t602\t{new};pos=4'
    header = f'{new}\t4\tFormat_desc\t1\t127\t8.4\n{new}\t127\tPrevious_gtids\t1\t158\t'

    def run_evidence(self, marker=marker, run_id='48992816069-1', file=old,
                     pos='545', seed='999-1', mode='review', digest=digest,
                     old_events=rotate, new_events=header, uuid='uuid', snapshot=proof):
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
        *"000466' FROM 545 LIMIT 129;"*|*"000130' FROM 158 LIMIT 129;"*) echo "$OLD_EVENTS" ;;
        *"000467' FROM 4 LIMIT 129;"*) echo "$NEW_EVENTS" ;;
        *) exit 1 ;;
    esac
}
LOG_FILE=ec2-baseline; LOG_POS=1234
''' + functions + ('\ncheck_review_evidence\n[[ "$LOG_FILE" == ec2-baseline && "$LOG_POS" == 1234 ]]' if mode == 'review' else '\ncheck_seed_run_id')
            return subprocess.run(['bash', '-c', code], env=dict(os.environ,
                REVIEW_MARKER=str(review), MARKER=str(seedfile), APPROVED_RUN_ID=run_id,
                RDS_UUID=uuid, MOCK_POS=pos, MOCK_FILE=file, DIGEST=digest, SNAPSHOT_PROOF=snapshot,
                OLD_EVENTS=old_events, NEW_EVENTS=new_events), capture_output=True, text=True)

    def test_review_matches_and_does_not_overwrite_seed_coord(self):
        result = self.run_evidence()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_rotation_only_with_unchanged_digest(self):
        result = self.run_evidence(file=self.new, pos='158')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('Verified binlog interval', result.stdout)

    @staticmethod
    def heartbeat(file, pos=158):
        # Observed RDS transaction shape, synthetic timestamp and transaction ID.
        parts = [(79, 'Anonymous_Gtid', "SET @@SESSION.GTID_NEXT= 'ANONYMOUS'"),
                 (84, 'Query', 'BEGIN'),
                 (193, 'Query', 'use `mysql`; INSERT INTO mysql.rds_heartbeat2(id, value) '
                                'values (1,1797135973591) ON DUPLICATE KEY UPDATE value = 1797135973591'),
                 (31, 'Xid', 'COMMIT /* xid=123 */')]
        events = []
        for length, kind, info in parts:
            events.append(f'{file}\t{pos}\t{kind}\t18\t{pos + length}\t{info}')
            pos += length
        return '\n'.join(events)

    def test_heartbeat_same_file_and_across_rotation(self):
        beat = self.heartbeat(self.old, 545)
        same = self.run_evidence(old_events=beat, pos='932')
        self.assertEqual(same.returncode, 0, same.stderr)
        rotated = self.run_evidence(file=self.new, pos='545',
            old_events=beat + '\n' + self.rotate.replace('545', '932').replace('602', '989'),
            new_events=self.header + '\n' + self.heartbeat(self.new))
        self.assertEqual(rotated.returncode, 0, rotated.stderr)

    def test_reported_same_file_158_to_545(self):
        file = 'mysql-bin-changelog.000130'
        marker = f'123-1 uuid {file} 158 {self.digest} {self.proof}'
        events = self.heartbeat(file)
        checked = self.run_evidence(marker=marker, run_id='123-1', file=file, old_events=events)
        self.assertEqual(checked.returncode, 0, checked.stderr)
        blocked = self.run_evidence(marker=marker, run_id='123-1', file=file,
                                    old_events=events.replace('mysql.rds_heartbeat2', 'mysql.other'))
        self.assertNotEqual(blocked.returncode, 0)
        self.assertNotIn('mysql.other', blocked.stderr + blocked.stdout)

    def test_no_partial_or_lookalike_heartbeat(self):
        beat = self.heartbeat(self.old, 545)
        for invalid in (beat.rsplit('\n', 1)[0], beat.replace('BEGIN', 'COMMIT'),
                        beat.replace('mysql.rds_heartbeat2', 'soldining.rds_heartbeat2'),
                        beat.replace('heartbeat2', 'heartbeat3'), beat.replace('(1,', '(2,'),
                        beat.replace('value = 179', 'value = 178'),
                        beat.replace('1797135973591)', '1797135973591); DELETE FROM soldining.menus'),
                        beat.replace('Xid\t18', 'Xid\t19'), beat.replace('Xid', 'Query'),
                        beat.replace('Anonymous_Gtid', 'Gtid'), beat.replace('xid=123', 'xid=PRIVATE'),
                        beat.replace('\t624\tQuery', '\t625\tQuery')):
            with self.subTest(events=invalid):
                result = self.run_evidence(old_events=invalid, pos='932')
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn('PRIVATE', result.stdout + result.stderr)
        for fields in [dict(pos='931'), dict(pos='933'), dict(pos='932', digest='d' * 64)]:
            self.assertNotEqual(self.run_evidence(old_events=beat, **fields).returncode, 0)

    def test_status_samples_legacy_review_without_showing_sql(self):
        # Use the reported interval and synthetic events, not actual RDS contents.
        source = (ROOT / 'db/failback-mysql.sh').read_text()
        fn = source[source.index('review_diagnostics() {'):source.index('if [[ "$MODE" == status ]]')]
        code = r'''set -euo pipefail
rds_val() { printf 'mysql-bin-changelog.000486\t877\n'; }
rds_mysql() {
    case "$*" in
        *"000484' FROM 545 LIMIT 16;"*) printf 'mysql-bin-changelog.000484\t545\tRotate\t1\t602\tPRIVATE\n' ;;
        *"000485' FROM 4 LIMIT 16;"*)
            printf 'mysql-bin-changelog.000485\t158\tQuery\t1\t249\tPRIVATE SQL\n'
            printf 'mysql-bin-changelog.000485\t249\tTable_map\t1\t318\ttable_id: 23 (mysql.PRIVATE)\n' ;;
        *"000486' FROM 4 LIMIT 16;"*) printf 'mysql-bin-changelog.000486\t710\tXid\t1\t877\tPRIVATE\n' ;;
        *) exit 1 ;;
    esac
}
''' + fn + '\nreview_diagnostics'
        with tempfile.TemporaryDirectory() as tmp:
            review = Path(tmp) / 'review'
            review.write_text(f'49001737961-1 uuid mysql-bin-changelog.000484 545 {self.digest}\n')
            result = subprocess.run(['bash', '-c', code], env=dict(os.environ, RDS_UUID='uuid',
                REVIEW_MARKER=str(review), MARKER=str(Path(tmp) / 'seed')), capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('000484:545 -> mysql-bin-changelog.000486:877', result.stdout)
        for text in ('000484:545-602 Rotate', '000485:158-249 Query', 'Table_map [mysql]', '000486:710-877 Xid'):
            self.assertIn(text, result.stdout)
        self.assertNotIn('PRIVATE', result.stdout + result.stderr)

    def test_review_starts_at_post_snapshot_coordinate(self):
        source = (ROOT / 'db/failback-mysql.sh').read_text()
        functions = source[source.index('verify_log_interval() {'):source.index('case "$MODE" in')]
        modes = source[source.index('case "$MODE" in'):source.index('\nbackup)')]
        code = r'''set -euo pipefail
fail() { echo "$*" >&2; exit 1; }
new_cycle_guard() { :; }
wait_ro() { [[ "$1" == 1 ]]; }
no_channel() { :; }
check_schema() { :; }
review_digest() { echo "$DIGEST"; }
read_coord() { LOG_FILE=$POINT_FILE; LOG_POS=$POINT_POS; }
local_mysql() { :; }
rds_val() { echo "$RDS_UUID"; }
rds_mysql() { [[ "$*" != *"SHOW BINLOG EVENTS"* ]] || fail 'unexpected log range'; }
''' + functions + '\nexecute_mode() {\n' + modes + r'''
esac
}
POINT_FILE=mysql-bin-changelog.000484 POINT_POS=545
MODE=snapshot-check execute_mode
POINT_FILE=mysql-bin-changelog.000486 POINT_POS=877
MODE=review execute_mode
MODE=review-check execute_mode
'''
        with tempfile.TemporaryDirectory() as tmp:
            review = Path(tmp) / 'review'
            result = subprocess.run(['bash', '-c', code], env=dict(os.environ, BASE=tmp,
                REVIEW_MARKER=str(review), PENDING_REVIEW=str(Path(tmp) / 'pending'),
                RUN_ID='123-1', APPROVED_RUN_ID='123-1', RDS_UUID='uuid', DIGEST=self.digest,
                SNAPSHOT_PROOF=self.proof), capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(review.read_text().split()[2:4], ['mysql-bin-changelog.000486', '877'])
            self.assertFalse((Path(tmp) / 'pending').exists())

    def test_snapshot_bound_to_review(self):
        for proof in ('', 'd' * 64):
            with self.subTest(proof=proof):
                result = self.run_evidence(snapshot=proof)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('review snapshot', result.stderr)

    def test_reject_stale_or_malformed_evidence(self):
        for changes in (dict(run_id='124-1'), dict(uuid='other'), dict(pos='546'),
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
                self.assertIn(f'{self.old}:545 {kind}', result.stderr)
                self.assertNotIn('PRIVATE_ROW', result.stderr + result.stdout)

    def test_seed_matches(self):
        self.assertEqual(self.run_evidence(run_id='999-1', mode='seed').returncode, 0)

    def test_wrong_seed(self):
        self.assertNotEqual(self.run_evidence(run_id='998-1', mode='seed').returncode, 0)


if __name__ == '__main__':
    unittest.main()
