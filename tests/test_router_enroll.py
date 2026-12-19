import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
TAG = "tag:sol-aws-router"
KEY = "tskey-auth-synthetic-only"


class Enrollment(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        for name, body in {
            "systemctl": '[[ "$*" == "enable --now tailscaled" ]]',
            "sleep": "exit 0",
            "aws": r'''
echo aws >> "$TMPDIR/calls"
[[ "$*" == *"soldesk/tailscale/aws-router-auth-key"* ]] || exit 2
if [[ -n "$DENY" ]]; then echo "$DENY $SECRET" >&2; exit 1; fi
echo "$SECRET"''',
            "tailscale": r'''
case "$1" in
  status) cat "$TMPDIR/state" ;;
  up)
    echo "$*" >> "$TMPDIR/calls"
    if [[ "$*" != "up --timeout=30s" ]]; then
      file=${2#--auth-key=file:}
      [[ $(stat -c %a "$file") == 600 && $(cat "$file") == "$TEST_KEY" ]] || exit 3
      [[ "$*" == *"--advertise-routes=10.10.21.0/24,10.10.22.0/24"* ]] || exit 4
      if [[ -n "$REJECT" ]]; then echo "expired $SECRET" >&2; exit 1; fi
    fi
    echo "$AFTER" > "$TMPDIR/state" ;;
  *) exit 5 ;;
esac''',
        }.items():
            path = self.tmp / name
            path.write_text("#!/bin/bash\nset -eu\n" + body + "\n")
            path.chmod(0o700)

    def invoke(self, backend="NeedsLogin", tags=(), secret=KEY, deny="", reject=""):
        trace = self.tmp / "calls"
        trace.write_text("")
        (self.tmp / "state").write_text(json.dumps(dict(BackendState=backend, Self=dict(Tags=tags))))
        env = dict(PATH=f"{self.tmp}:/usr/bin:/bin", TMPDIR=str(self.tmp), SECRET=secret,
                   TEST_KEY=KEY, DENY=deny, REJECT=reject,
                   AFTER=json.dumps(dict(BackendState="Running", Self=dict(Tags=[TAG]))))
        proc = subprocess.run(["bash", "dr/azure/router-enroll.sh"], cwd=ROOT, env=env,
                              capture_output=True, text=True, timeout=10)
        self.calls = trace.read_text()
        self.assertNotIn(KEY, proc.stdout + proc.stderr + self.calls)
        self.assertFalse(list(self.tmp.glob("sol-router.*")))
        self.assertEqual(proc.returncode, 0 if not proc.stdout or "ENROLLED" in proc.stdout else 1,
                         proc.stderr)
        return proc.stdout.strip()

    def test_fresh_instance(self):
        for key in [KEY + "\r", json.dumps({"auth_key": KEY})]:
            self.assertEqual(self.invoke(secret=key), "SOL_ROUTER_ENROLLED")
            self.assertEqual(self.calls.count("aws\n"), 1)
            self.assertIn("--auth-key=file:", self.calls)

    def test_running_and_stopped_do_not_read_secret(self):
        self.assertEqual(self.invoke("Running", [TAG]), "")
        self.assertEqual(self.calls, "")
        self.assertEqual(self.invoke("Stopped", [TAG]), "")
        self.assertEqual(self.calls, "up --timeout=30s\n")

    def test_no_identity_takeover(self):
        for state in ["Running", "Stopped", "NeedsLogin"]:
            self.assertEqual(self.invoke(state, ["tag:other"]), "SOL_ROUTER_IDENTITY_UNEXPECTED")
            self.assertEqual(self.calls, "")
        self.assertEqual(self.invoke("NeedsMachineAuth"), "SOL_ROUTER_DEVICE_APPROVAL_REQUIRED")
        self.assertEqual(self.calls, "")

    def test_secret_errors_are_sanitized(self):
        for msg, reason in [("AccessDeniedException", "SECRET_ACCESS_DENIED"),
                            ("ResourceNotFoundException", "SECRET_MISSING"),
                            ("AccessDenied kms:Decrypt", "SECRET_KMS_DENIED")]:
            self.assertEqual(self.invoke(deny=msg), "SOL_ROUTER_" + reason)
            self.assertNotIn("up ", self.calls)
        for bad in ["", KEY + "\n" + KEY, json.dumps({"auth_key": KEY, "authKey": KEY})]:
            self.assertEqual(self.invoke(secret=bad), "SOL_ROUTER_SECRET_FORMAT")
            self.assertNotIn("up ", self.calls)
        self.assertEqual(self.invoke(reject="yes"), "SOL_ROUTER_KEY_REJECTED")

    def test_app_deploy_gates_on_current_bastion(self):
        deploy = (ROOT / ".github/workflows/azure-deploy.yml").read_text()
        gate = deploy.index("run: bash dr/azure/dr.sh repair-network")
        self.assertLess(deploy.index("Verify Azure VM"), gate)
        check = deploy.index("run: bash dr/azure/dr.sh check-network")
        self.assertLess(gate, check)
        self.assertLess(check, deploy.index("Build deployment script"))
        self.assertIn("steps.routers.outcome == 'failure'", deploy)


class DailySSM(unittest.TestCase):
    def repair(self, ids, failure="", polls="Success"):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            aws = base / "aws"
            aws.write_text(r"""#!/bin/bash
set -eu
case "$1:$2" in
  sts:get-caller-identity) echo 350353785437 ;;
  ec2:describe-instances) echo "$IDS" ;;
  ssm:send-command)
    echo "$4" >> "$TMPDIR/targets"
    if [[ -n "$FAIL" && ! -f "$TMPDIR/attempt" ]]; then
      touch "$TMPDIR/attempt"
      echo "($FAIL)" >&2
      exit 1
    fi
    params=$(echo "$8" | cut -c8-)
    jq -er '.commands[0]' "$params" > "$TMPDIR/remote"
    echo command ;;
  ssm:get-command-invocation)
    echo "{\"Status\":\"$STATUS\",\"StandardOutputContent\":\"SOL_ROUTER_OK\"}" ;;
  *) exit 2 ;;
esac
""")
            aws.chmod(0o700)
            (base / "sleep").symlink_to("/bin/true")
            trace = base / "targets"
            trace.touch()
            env = dict(PATH=f"{tmp}:/usr/bin:/bin", TMPDIR=tmp, IDS=json.dumps(ids),
                       FAIL=failure, STATUS=polls)
            result = subprocess.run(["bash", "dr/azure/dr.sh", "repair-router"], cwd=ROOT,
                                    env=env, capture_output=True, text=True, timeout=10)
            if not result.returncode:
                remote = base / "remote"
                subprocess.run(["bash", "-n", remote], check=True)
                self.assertIn("ExecStartPre=/usr/local/sbin/sol-aws-router-enroll", remote.read_text())
                self.assertIn("OnUnitInactiveSec=3min", remote.read_text())
            return result.returncode, trace.read_text().splitlines()

    def test_new_ssm_registration_and_changed_instance_id(self):
        self.assertEqual(self.repair(["i-aaaa"], "InvalidInstanceId"), (0, ["i-aaaa", "i-aaaa"]))
        self.assertEqual(self.repair(["i-bbbb"]), (0, ["i-bbbb"]))

    def test_fail_closed_on_ambiguous_target_or_ssm_failure(self):
        for ids in [[], ["i-aaaa", "i-bbbb"]]:
            code, sent = self.repair(ids)
            self.assertNotEqual(code, 0)
            self.assertEqual(sent, [])
        for err, status in [("AccessDeniedException", "Success"), ("", "Failed")]:
            code, sent = self.repair(["i-bbbb"], err, status)
            self.assertNotEqual(code, 0)
            self.assertEqual(sent, ["i-bbbb"])
