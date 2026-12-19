"""Offline tests for current-IP resolution and the scoped Azure plan guard."""
import copy
import importlib.util
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, ROOT / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


guard = load("guard", "infra/azure/scripts/verify-rds-sync-plan.py")
tailscale = load("configure_tailscale", "dr/azure/configure-tailscale.py")


class CrossCloudTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        for name, script in {
            "aws": '''#!/bin/bash
set -eu
case "$1:$2" in
  sts:get-caller-identity) echo "$MOCK_ACCOUNT";;
  rds:describe-db-instances) [[ "$MOCK_ERROR" == 0 ]]; echo "$MOCK_RDS";;
  ssm:get-parameter) echo "$MOCK_STATE";;
  *) exit 99;;
esac
''',
            "getent": '#!/bin/bash\nprintf "%s STREAM test\\n" "$MOCK_IP"\n',
            "sleep": "#!/bin/bash\nexit 0\n",
        }.items():
            p = Path(directory.name) / name
            p.write_text(script)
            p.chmod(0o755)
        self.env = {
            **os.environ, "PATH": directory.name + ":" + os.environ["PATH"],
            "AWS_REGION": "ap-northeast-2", "AWS_ACCOUNT_ID": "123456789012",
            "MOCK_ACCOUNT": "123456789012", "MOCK_ERROR": "0",
            "MOCK_RDS": '[{"status":"available","host":"sol.test.rds.amazonaws.com","port":3306}]',
            "MOCK_STATE": '{"state":"NORMAL"}', "MOCK_IP": "10.10.21.93",
        }

    def resolve(self, mode="required"):
        return subprocess.run(
            ["bash", str(ROOT / "infra/azure/scripts/resolve-aws-rds-ip.sh"), mode],
            env=self.env, capture_output=True, text=True, timeout=10,
        )

    def test_live_rds(self):
        result = self.resolve()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "10.10.21.93")

    def test_first_build_and_required(self):
        self.env["MOCK_RDS"] = "[]"
        result = self.resolve("allow-absent")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "")
        self.assertNotEqual(self.resolve().returncode, 0)

    def test_api_failure_not_absence(self):
        self.env["MOCK_ERROR"] = "1"
        self.assertNotEqual(self.resolve("allow-absent").returncode, 0)

    def test_non_normal_blocked(self):
        self.env["MOCK_STATE"] = '{"state":"EC2_PRIMARY"}'
        self.assertNotEqual(self.resolve().returncode, 0)

    def test_wrong_aws_account(self):
        self.env["MOCK_ACCOUNT"] = "999999999999"
        self.assertNotEqual(self.resolve().returncode, 0)

    def test_invalid_rds_address(self):
        self.env["MOCK_IP"] = "10.99.21.93"
        self.assertNotEqual(self.resolve().returncode, 0)

    def test_scoped_plan(self):
        plan = {
            "resource_changes": [
                {"address": addr, "change": {"actions": ["update"]}}
                for addr in guard.TARGETS
            ],
            "planned_values": {"root_module": {"resources": [
                {"address": addr, "values": {field: "10.10.21.93/32"}}
                for addr, field in guard.TARGETS.items()
            ]}},
        }
        guard.check(plan, "10.10.21.93")
        for address, actions in (
            ("azurerm_linux_virtual_machine.dr_app", ["update"]),
            (next(iter(guard.TARGETS)), ["delete", "create"]),
        ):
            modified = copy.deepcopy(plan)
            modified["resource_changes"].append(
                {"address": address, "change": {"actions": actions}})
            with self.assertRaises(ValueError):
                guard.check(modified, "10.10.21.93")
        with self.assertRaises(ValueError):
            guard.check(plan, "10.10.22.111")

    def test_tailscale_routes(self):
        self.assertEqual(tailscale.validate_routes("10.20.21.0/24"), "10.20.21.0/24")
        for routes in ("0.0.0.0/0", "10.10.21.0/24", "10.20.11.0/24"):
            with self.assertRaises(ValueError):
                tailscale.validate_routes(routes)


if __name__ == "__main__":
    unittest.main()
