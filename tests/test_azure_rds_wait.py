"""Offline checks for the bounded Azure VM -> RDS readiness gate."""
import contextlib
import importlib.util
import io
from pathlib import Path
import subprocess
import unittest
from unittest.mock import MagicMock, patch

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("wait_rds_path", ROOT / "dr/azure/wait-rds-path.py")
dr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(dr)
HOST = "10.10.21.155"


class RDSWaitTests(unittest.TestCase):
    def run_wait(self, statuses):
        clock = [0]
        status = iter(statuses)

        def probe(ip, deadline):
            self.assertEqual(ip, HOST)
            self.assertEqual(deadline, 300)
            return next(status)

        def sleep(seconds):
            clock[0] += seconds

        out = io.StringIO()
        with patch.object(dr.time, "monotonic", side_effect=lambda: clock[0]), \
             patch.object(dr.time, "sleep", side_effect=sleep) as sleeper, \
             patch.object(dr, "probe", side_effect=probe) as check, \
             contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            ok = dr.wait(HOST)
        return ok, clock[0], out.getvalue(), check.call_count, sleeper.call_count

    def test_immediate_success(self):
        ok, elapsed, output, checks, sleeps = self.run_wait(["PASS"])
        self.assertTrue(ok)
        self.assertEqual((elapsed, checks, sleeps), (0, 1, 0))
        self.assertIn("SOL_DR_TAILSCALE_RDS_TCP_SUCCESS", output)

    def test_delayed_route_and_tcp_recovery(self):
        ok, elapsed, output, checks, sleeps = self.run_wait(
            ["ROUTE_PENDING", "TCP_PENDING", "TCP_PENDING", "PASS"])
        self.assertTrue(ok)
        self.assertEqual((elapsed, checks, sleeps), (45, 4, 3))
        self.assertIn("attempt=4 status=PASS", output)

    def test_persistent_failure_is_bounded(self):
        ok, elapsed, output, checks, sleeps = self.run_wait(["TCP_PENDING"] * 20)
        self.assertFalse(ok)
        self.assertEqual((elapsed, checks, sleeps), (300, 20, 20))
        self.assertIn("SOL_DR_TAILSCALE_RDS_TCP_FAILED", output)
        self.assertNotIn("SOL_DR_TAILSCALE_RDS_TCP_SUCCESS", output)

    def test_invalid_ip_never_probed(self):
        with patch.object(dr, "probe") as check:
            for ip in ("8.8.8.8", "invalid", "10.20.21.4"):
                with self.assertRaises(ValueError):
                    dr.wait(ip)
            check.assert_not_called()

    def test_wrong_route_never_attempts_tcp(self):
        with patch.object(dr.time, "monotonic", return_value=0), \
             patch.object(dr.subprocess, "run", return_value=subprocess.CompletedProcess(
                 [], 0, stdout=f"{HOST} dev eth0")), \
             patch.object(dr.socket, "create_connection") as tcp:
            self.assertEqual(dr.probe(HOST, 300), "ROUTE_PENDING")
            tcp.assert_not_called()

    def test_tcp_timeout_and_success(self):
        with patch.object(dr.time, "monotonic", return_value=0), \
             patch.object(dr.subprocess, "run", return_value=subprocess.CompletedProcess(
                 [], 0, stdout=f"{HOST} dev tailscale0 table 52")), \
             patch.object(dr.socket, "create_connection", side_effect=TimeoutError):
            self.assertEqual(dr.probe(HOST, 300), "TCP_PENDING")
        with patch.object(dr.time, "monotonic", return_value=299), \
             patch.object(dr.subprocess, "run", return_value=subprocess.CompletedProcess(
                 [], 0, stdout=f"{HOST} dev tailscale0 table 52")) as route, \
             patch.object(dr.socket, "create_connection", return_value=MagicMock()) as tcp:
            self.assertEqual(dr.probe(HOST, 300), "PASS")
            self.assertEqual(route.call_args.kwargs["timeout"], 1)
            tcp.assert_called_once_with((HOST, 3306), timeout=1)

    def test_both_remote_packages_and_gate(self):
        for path in ("dr/azure/repair-network.sh", ".github/workflows/azure-deploy.yml"):
            self.assertIn("wait-rds-path.py", (ROOT / path).read_text())
        self.assertIn('python3 wait-rds-path.py "$rds_ip"',
                      (ROOT / "dr/azure/install-tailscale.sh").read_text())
        workflow = (ROOT / ".github/workflows/azure-replication.yml").read_text()
        self.assertIn('run: bash dr/azure/dr.sh check-network', workflow)
        self.assertIn("success() && inputs.daily", workflow)


if __name__ == "__main__":
    unittest.main()
