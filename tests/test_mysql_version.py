"""Exercise the bootstrap check and the RDS/EC2 version pin without AWS credentials."""
from pathlib import Path
import re
import subprocess
import sys
import unittest

ROOT = Path(__file__).resolve().parents[1]


class MysqlVersionTests(unittest.TestCase):
    def test_exact_shared_terraform_version(self):
        aws = ROOT / 'infra/aws'
        main = (aws / 'main.tf').read_text()
        variables = (aws / 'variables.tf').read_text()
        spec = variables.split('variable "mysql_engine_version" {', 1)[1].split('\n}', 1)[0]
        version = re.search(r'default\s*=\s*"(8\.4\.\d+)"', spec).group(1)
        self.assertRegex(main, r'engine_version\s*=\s*var\.mysql_engine_version\b')
        self.assertRegex(main, r'mysql_image\s*=\s*"mysql:\$\{var\.mysql_engine_version\}"')
        self.assertIn('target_image=mysql:' + version + '\n', (ROOT / 'tests/ha/mysql-failback.sh').read_text())

    def test_bootstrap_accepts_only_matching_84_patches(self):
        script = (ROOT / 'db/init-replication.sh').read_text()
        check = script.split('python3 - "$SOURCE_VERSION" "$REPLICA_VERSION"', 1)[1]
        code = check.split('\n', 1)[1].split('\nPY\n', 1)[0]
        for rds, ec2, expected in [
                ('8.4.13', '8.4.13', True), ('8.4.13-log', '8.4.13', True),
                ('8.4.11', '8.4.13', False), ('8.4.13', '8.4.11', False),
                ('8.0.45', '8.0.45', False), ('8.4', '8.4', False)]:
            with self.subTest(rds=rds, ec2=ec2):
                result = subprocess.run([sys.executable, '-c', code, rds, ec2],
                                        text=True, capture_output=True, timeout=5)
                self.assertEqual(result.returncode == 0, expected, result.stderr)
