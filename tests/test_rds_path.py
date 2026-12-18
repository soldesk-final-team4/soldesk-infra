"""Offline route, identity, disclosure, and RDS ingress regression checks."""
import contextlib
import io
import json
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import patch, Mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "dr/azure"))
import check_rds_path as path

IP = "10.10.21.21"
NODE = "nCurrentAWS"
SELF = dict(ID=NODE, Online=True, Tags=["tag:sol-aws-router"], AllowedIPs=list(path.NETWORKS))
BASTION = dict(PrivateIpAddress="10.10.1.26", SecurityGroups=[{"GroupId": "sg-bastion"}])


def probe(role, me=None, old=None, login=True, accept=True):
    net = dict(Self=me or SELF, Peer={"current": SELF, "previous": old or {}},
               BackendState="Running" if login else "NeedsLogin", AuthURL="PRIVATE")
    prefs = dict(RouteAll=accept, NoSNAT=False, AdvertiseRoutes=list(path.NETWORKS), Persist="PRIVATE")
    device = "tailscale0 table 52" if role == "azure" else "eth0"
    fake = {"tailscale status --json": json.dumps(net), "tailscale debug prefs": json.dumps(prefs),
            "ip -4 route get " + IP: IP + " dev " + device, "sysctl -n net.ipv4.ip_forward": "1",
            "systemctl is-active sol-aws-tailscale.timer": "active"}
    def run(cmd, **kwargs):
        return Mock(stdout=fake[" ".join(cmd)])
    script = path.payload(role, IP, NODE)
    subprocess.run(["bash", "-n"], input=script, text=True, check=True)
    out = io.StringIO()
    with patch("subprocess.run", side_effect=run), patch("socket.create_connection"), \
            patch.object(sys, "argv", ["-", IP, role, NODE]), contextlib.redirect_stdout(out):
        exec(path.PROBE, {})
    assert "PRIVATE" not in out.getvalue()
    return path.decode(out.getvalue())


class RouteTests(unittest.TestCase):
    def test_aws_approval_separate_from_advertisement(self):
        a = probe("aws")
        self.assertTrue(path.present_aws(a, set(path.NETWORKS)))
        self.assertFalse(path.present_aws(a, set()))
        self.assertFalse(path.present_aws(dict(a, snat=False), set(path.NETWORKS)))

    def test_logged_out(self):
        self.assertFalse(path.present_aws(probe("aws", me=dict(Online=False), login=False), None))

    def test_exact_old_route_only(self):
        for host, expected in [("10.10.21.163", True), (IP, False)]:
            stale = dict(ID="old", Online=False, AllowedIPs=[host + "/32"])
            a = probe("azure", old=stale)
            self.assertEqual(path.present_azure(a), expected)

    def test_route_acceptance_and_tcp(self):
        self.assertFalse(path.present_azure(probe("azure", accept=False)))
        self.assertFalse(path.present_azure(dict(probe("azure"), tcp="TIMEOUT")))

    def test_sg(self):
        rule = dict(IpProtocol="tcp", FromPort=3306, ToPort=3306, UserIdGroupPairs=BASTION["SecurityGroups"])
        def match(r):
            return path.sg_match([{"IpPermissions": [r]}], BASTION)
        self.assertEqual(match(rule), ["BASTION_SG"])
        self.assertEqual(match(dict(rule, IpProtocol="udp")), [])
        self.assertEqual(match(dict(rule, FromPort=443, ToPort=443)), [])
        self.assertEqual(match(dict(rule, UserIdGroupPairs=[{"GroupId": "sg-other"}])), [])
        self.assertEqual(match(dict(IpProtocol="-1", IpRanges=[{"CidrIp": "0.0.0.0/0"}])), ["PUBLIC_WARNING"])
        self.assertEqual(match(dict(IpProtocol="-1", IpRanges=[{"CidrIp": "10.10.1.26/32"}])), ["CIDR"])

    def test_only_sol_db_subnets(self):
        for ip, node in [("10.99.21.21", NODE), (IP, "x;id"), ("10.10.21.21;id", NODE)]:
            with self.assertRaises(ValueError):
                path.payload("azure", ip, node)

    def test_daily_policy_limits(self):
        folder = Path(path.__file__).parent
        policy = json.loads((folder / 'tailscale-policy.fragment.json').read_text())
        routes = policy["autoApprovers"]["routes"]
        self.assertEqual(routes, {**{cidr: ["tag:sol-aws-router"] for cidr in path.NETWORKS},
                                  "10.20.21.0/24": ["tag:sol-azure-dr"]})
        self.assertTrue(all(g["ip"] == ["tcp:3306"] for g in policy["grants"]))

    def test_only_applied_routes_enable_daily_bootstrap(self):
        workflows = Path(path.__file__).resolve().parents[2] / ".github/workflows"
        infra = (workflows / "azure-infra.yml").read_text()
        gate = infra.split("id: network_ready", 1)[1].split("run:", 1)[0]
        self.assertIn("steps.live_rds.outputs.found == 'true'", gate)
        self.assertIn("env.OPERATION == 'sync-rds'", gate)
        self.assertIn("env.OPERATION == 'apply'", gate)
        self.assertNotIn("destroy", gate)
        self.assertNotIn("plan", gate)
        self.assertIn("needs.cd.outputs.network_ready == 'true'", infra)
        dr = (workflows / "azure-replication.yml").read_text()
        self.assertIn("success() && inputs.daily", dr)
        self.assertIn("vars.AZURE_DR_BOOTSTRAP_EMPTY == 'true'", dr)
        self.assertLess(dr.index("dr.sh check-network"), dr.index("dr.sh bootstrap-empty"))
