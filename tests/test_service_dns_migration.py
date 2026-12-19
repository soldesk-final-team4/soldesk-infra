"""Offline (stubbed AWS/TF) checks for controlled DNS adoption and destroy."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "infra/aws/scripts"
ZONE = "Z021108911LKYR6GOH71L"
DOMAIN = "soldeskdj.store"
CF = "current.cloudfront.net"

AWS = """#!/bin/bash
set -eu
case "$1:$2" in
  sts:get-caller-identity) echo "${TEST_ACCOUNT:-350353785437}";;
  route53:list-resource-record-sets) cat "$LIVE_FILE";;
  *) exit 99;;
esac
"""
AZ = """#!/bin/bash
set -eu
echo "azure-live-lookup $*" >> "$TRACE_FILE"
[[ "${AZ_FAIL:-0}" == 0 ]]
echo '{"ip":"20.249.44.130","state":"Succeeded"}'
"""
TF = """#!/bin/bash
set -eu
printf '%s\\n' "$*" >> "$TRACE_FILE"
shift
case "$1" in
  init|import|apply) ;;
  plan) echo "plan-ip=${TF_VAR_azure_gateway_public_ip:-}" >> "$TRACE_FILE";;
  show) printf '%s\\n' "$TEST_PLAN_JSON";;
  "state") [[ "$2" == pull ]]; cat "$STATE_FILE";;
  output)
    case "${@: -1}" in
      distribution_domain_name) echo current.cloudfront.net;;
      distribution_hosted_zone_id) echo Z2FDTNDATAQYW2;;
      *) exit 98;;
    esac;;
  *) exit 99;;
esac
"""


def record(identifier, failover):
    base = {"Name": DOMAIN + ".", "Type": "A", "SetIdentifier": identifier,
            "Failover": failover, "HealthCheckId": "old-id"}
    if failover == "PRIMARY":
        base["AliasTarget"] = {"HostedZoneId": ZONE,
                               "DNSName": "aws-health." + DOMAIN + ".",
                               "EvaluateTargetHealth": False}
    else:
        base["TTL"] = 60
        base["ResourceRecords"] = [{"Value": "192.0.2.5"}]
    return base


def resource(kind, name, attrs=None):
    return {"mode": "managed", "type": kind, "name": name,
            "instances": [{"attributes": attrs or {}}]}


def managed_apex(name, identifier):
    return resource("aws_route53_record", name,
                    {"zone_id": ZONE, "name": DOMAIN, "type": "A",
                     "set_identifier": identifier})


class ServiceDNSMigrationTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        directory = Path(tmp.name)
        for name, script in (("aws", AWS), ("terraform", TF), ("az", AZ)):
            exe = directory / name
            exe.write_text(script)
            exe.chmod(0o755)
        self.state_file = directory / "state.json"
        self.live_file = directory / "live.json"
        self.trace = directory / "trace"
        self.live = [record("AWS-PRIMARY", "PRIMARY"),
                     record("AZURE-SECONDARY", "SECONDARY")]
        self.resources = [resource("aws_route53_record", name)
                          for name in ("aws_health", "azure_health")]
        self.resources += [resource("aws_route53_health_check", name)
                           for name in ("primary", "secondary")]
        self.env = {**os.environ, "PATH": str(directory) + ":" + os.environ["PATH"],
                    "TF_STATE_BUCKET": "test-bucket",
                    "AZURE_SUBSCRIPTION_ID": "mock-subscription",
                    "TEST_PLAN_JSON": '{"resource_changes":[]}',
                    "TF_VAR_azure_gateway_public_ip": "192.0.2.6",
                    "LIVE_FILE": str(self.live_file),
                    "STATE_FILE": str(self.state_file), "TRACE_FILE": str(self.trace)}

    def run_script(self, name, *args):
        self.live_file.write_text(json.dumps(self.live))
        self.state_file.write_text(json.dumps({"resources": self.resources}))
        return subprocess.run(["bash", str(SCRIPTS / name), *args],
                              cwd=ROOT, env=self.env, text=True, capture_output=True)

    def commands(self):
        return self.trace.read_text() if self.trace.exists() else ""

    def test_adopt_pair_and_review_without_apply(self):
        result = self.run_script("adopt-service-dns.sh")
        self.assertEqual(result.returncode, 0, result.stderr)
        trace = self.commands()
        self.assertIn("aws_route53_record.web " + ZONE + "_" + DOMAIN + "_A_AWS-PRIMARY", trace)
        self.assertIn("aws_route53_record.web_secondary " + ZONE + "_" + DOMAIN + "_A_AZURE-SECONDARY", trace)
        self.assertIn(" plan ", trace)
        self.assertNotIn(" apply ", trace)
        self.assertNotIn("state rm", trace)

    def test_repeat_adoption_skips_managed_records(self):
        self.resources += [managed_apex("web", "AWS-PRIMARY"),
                           managed_apex("web_secondary", "AZURE-SECONDARY")]
        result = self.run_script("adopt-service-dns.sh")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn(" import ", self.commands())

    def test_partial_adoption_imports_only_missing_record(self):
        self.resources.append(managed_apex("web", "AWS-PRIMARY"))
        result = self.run_script("adopt-service-dns.sh")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("aws_route53_record.web " + ZONE, self.commands())
        self.assertIn("aws_route53_record.web_secondary " + ZONE, self.commands())

    def test_legacy_state_or_unexpected_live_record_refuses_import(self):
        self.resources.append(managed_apex("web_secondary", "wrong"))
        result = self.run_script("adopt-service-dns.sh")
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn(" import ", self.commands())
        self.resources.pop()
        self.live[0].pop("SetIdentifier")
        result = self.run_script("adopt-service-dns.sh")
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn(" import ", self.commands())

    def test_missing_prerequisite_refuses_import(self):
        self.resources.pop()
        result = self.run_script("adopt-service-dns.sh")
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn(" import ", self.commands())

    def test_destroy_refuses_unmanaged_apex(self):
        result = self.run_script("terraform-stage.sh", "service-dns", "destroy")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Unmanaged apex", result.stderr)
        self.assertNotIn(" plan ", self.commands())

    def test_destroy_cleans_partial_state_without_apex(self):
        self.live = []
        result = self.run_script("terraform-stage.sh", "service-dns", "destroy")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(" -destroy ", self.commands())
        self.assertIn(" -var=azure_gateway_public_ip=192.0.2.1 ", self.commands())

    def test_destroy_accepts_managed_pair(self):
        self.resources += [managed_apex("web", "AWS-PRIMARY"),
                           managed_apex("web_secondary", "AZURE-SECONDARY")]
        result = self.run_script("terraform-stage.sh", "service-dns", "destroy")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(" -destroy ", self.commands())

    def test_empty_destroy_is_noop(self):
        self.resources = []
        self.live = []
        result = self.run_script("terraform-stage.sh", "service-dns", "destroy")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn(" plan ", self.commands())

    def test_apply_never_uses_destroy_inputs(self):
        result = self.run_script("terraform-stage.sh", "service-dns", "apply")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("destroy-only.invalid", self.commands())
        self.assertNotIn("192.0.2.1", self.commands())
        self.assertIn("plan-ip=20.249.44.130", self.commands())

    def test_apply_refuses_stale_fallback_if_azure_lookup_fails(self):
        self.env["AZ_FAIL"] = "1"
        result = self.run_script("terraform-stage.sh", "service-dns", "apply")
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn(" apply ", self.commands())

    def test_apply_refuses_delete_plan(self):
        self.env["TEST_PLAN_JSON"] = '{"resource_changes":[{"change":{"actions":["delete","create"]}}]}'
        result = self.run_script("terraform-stage.sh", "service-dns", "apply")
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn(" apply ", self.commands())


if __name__ == "__main__":
    unittest.main()
