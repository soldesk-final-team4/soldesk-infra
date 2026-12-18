"""Offline tests: mock ip without changing the test host's network."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / 'dr/azure/configure-local-routing.sh'
RULE = '2490: from all to 10.20.21.0/24 lookup main\n'


class LocalRoutingTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        directory = Path(self.tmp.name)
        self.rules = directory / 'rules'
        self.rules.write_text('')
        mock_ip = directory / 'ip'
        mock_ip.write_text('''#!/usr/bin/env bash
set -eu
case "$*" in
  '-4 rule show') cat "$MOCK_RULES" ;;
  '-4 rule add priority 2490 to 10.20.21.0/24 lookup main')
    printf '2490:\\tfrom all to 10.20.21.0/24 lookup main\\n' >> "$MOCK_RULES" ;;
  '-4 route show table main default') printf '%s\\n' "$MOCK_DEFAULT" ;;
  '-4 route get 10.20.21.4') printf '%s\\n' "$MOCK_ROUTE" ;;
  *) exit 99 ;;
esac
''')
        mock_ip.chmod(0o755)
        self.env = dict(os.environ, PATH=str(directory) + ':' + os.environ['PATH'],
                        MOCK_RULES=str(self.rules),
                        MOCK_DEFAULT='default via 10.20.11.1 dev eth0',
                        MOCK_ROUTE='10.20.21.4 via 10.20.11.1 dev eth0 src 10.20.11.4')

    def invoke(self, mode='apply'):
        return subprocess.run(['bash', str(SCRIPT), mode], env=self.env,
                              capture_output=True, text=True, timeout=5)

    def test_new_rule_and_repeat(self):
        for mode in ('apply', 'apply', 'verify'):
            result = self.invoke(mode)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn('SOL_DR_LOCAL_ROUTING_SUCCESS', result.stdout)
        self.assertEqual(self.rules.read_text().replace('\t', ' '), RULE)

    def test_adopt_existing_manual_rule(self):
        self.rules.write_text(RULE)
        self.assertEqual(self.invoke().returncode, 0)
        self.assertEqual(self.rules.read_text(), RULE)

    def test_conflict_never_overwritten(self):
        conflict = '2490: from all to 10.99.0.0/16 lookup main\n'
        self.rules.write_text(conflict)
        self.assertNotEqual(self.invoke().returncode, 0)
        self.assertEqual(self.rules.read_text(), conflict)

    def test_duplicate_refused(self):
        self.rules.write_text(RULE * 2)
        self.assertNotEqual(self.invoke().returncode, 0)
        self.assertEqual(self.rules.read_text(), RULE * 2)

    def test_verify_missing_rule_is_read_only(self):
        self.assertNotEqual(self.invoke('verify').returncode, 0)
        self.assertEqual(self.rules.read_text(), '')

    def test_tailscale_route_rejected(self):
        self.env['MOCK_ROUTE'] = '10.20.21.4 dev tailscale0 table 52 src 100.119.75.34'
        self.assertNotEqual(self.invoke().returncode, 0)

    def test_no_primary_default_rejected(self):
        self.env['MOCK_DEFAULT'] = ''
        self.assertNotEqual(self.invoke().returncode, 0)

    def test_non_eth0_primary_supported(self):
        self.env['MOCK_DEFAULT'] = 'default via 10.20.11.1 dev ens3'
        self.env['MOCK_ROUTE'] = '10.20.21.4 via 10.20.11.1 dev ens3 src 10.20.11.4'
        self.assertEqual(self.invoke().returncode, 0)

    def test_workflow_packages_and_validates_files(self):
        workflow = (ROOT / '.github/workflows/azure-deploy.yml').read_text()
        for name in ('configure-local-routing.sh', 'sol-azure-local-routing.service'):
            self.assertIn(name + ' \\\n', workflow)
        self.assertIn('test_azure_local_routing.py', workflow)
        install = (ROOT / 'dr/azure/install-tailscale.sh').read_text()
        self.assertLess(install.index('systemctl restart sol-azure-local-routing.service'),
                        install.index('python3 configure-tailscale.py'))
        self.assertIn('/usr/local/sbin/sol-azure-local-routing verify', install)


if __name__ == '__main__':
    unittest.main()
