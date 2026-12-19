"""Offline safety tests. No credentials, network or database writes."""
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "dr/azure"))
import replicate as dr
from dr_replication import channel_ready

HOST = "sol-rds-mysql.test.ap-northeast-2.rds.amazonaws.com"
GOOD = dict(Source_User="soldining_dr_repl", Source_Host=HOST, Source_Port=3306,
            Source_UUID="uuid", Source_SSL_Allowed="Yes", Replica_SQL_Running="Yes",
            Replica_IO_Running="Yes", Last_SQL_Errno=0, Last_IO_Errno=0,
            Seconds_Behind_Source=0, Read_Source_Log_Pos=342, Exec_Source_Log_Pos=342,
            Source_Log_File="mysql-bin.000001", Relay_Source_Log_File="mysql-bin.000001")
DOWN = dict(GOOD, Replica_IO_Running="Connecting", Last_IO_Errno=2005,
            Seconds_Behind_Source=None)


class AzureDRTests(unittest.TestCase):
    def test_online(self):
        self.assertTrue(channel_ready(GOOD, HOST))
        for field, value in (("Source_UUID", ""), ("Source_User", "admin"), ("Source_Host", "other"),
                             ("Source_SSL_Allowed", "No"), ("Seconds_Behind_Source", 6),
                             ("Seconds_Behind_Source", None), ("Last_SQL_Errno", 1062),
                             ("Replica_SQL_Running", "No"), ("Last_IO_Errno", 1236)):
            self.assertFalse(channel_ready(dict(GOOD, **{field: value}), HOST))

    def test_outage(self):
        self.assertTrue(channel_ready(DOWN, HOST))
        self.assertFalse(channel_ready(DOWN, HOST, False))
        for field, value in (("Exec_Source_Log_Pos", 200), ("Last_IO_Errno", 1045),
                             ("Source_Log_File", "bin.000002"), ("Replica_IO_Running", "No"),
                             ("Replica_SQL_Running", "No"), ("Last_SQL_Errno", 1146)):
            self.assertFalse(channel_ready(dict(DOWN, **{field: value}), HOST))

    def test_no_overwrite_or_partial_schema(self):
        expected = dict.fromkeys(dr.TABLES, "InnoDB")
        for source, dest, channel in [(expected, expected, False), (expected, {"menus": "InnoDB"}, False),
                                      (expected, {}, True), (dict(expected, menus="MyISAM"), {}, False)]:
            with patch.object(dr, "inventory", side_effect=[source, dest]):
                with self.assertRaises(dr.Blocked):
                    dr.check_schema(None, None, channel)

    def test_verification_requires_position_and_uuid(self):
        with patch.object(dr, "position", return_value=("mysql-bin.000001", 342)), \
                patch.object(dr.time, "sleep"):
            with patch.object(dr, "one", return_value=GOOD):
                dr.verify(None, None, HOST, "uuid")
                with self.assertRaises(dr.Blocked):
                    dr.verify(None, None, HOST, "wrong")
            with patch.object(dr, "one", return_value=dict(GOOD, Exec_Source_Log_Pos=341)):
                with self.assertRaises(dr.Blocked):
                    dr.verify(None, None, HOST, "uuid")

    def test_dns_separates_primary_and_replication_health(self):
        dns = ROOT / "infra/aws/stages/service-dns"
        primary, secondary = (dns / "healthcheck.tf").read_text().split(
            'resource "aws_route53_health_check" "secondary"')
        self.assertIn('"/api/ready"', primary)
        self.assertIn('"/api/dr-ready"', secondary)
        self.assertNotIn('"/api/health"', secondary)
        self.assertIn("evaluate_target_health = false", primary)  # direct CloudFront alias
        self.assertIn("default     = true", (dns / "main.tf").read_text())

    def test_bootstrap_only_manages_the_source_replication_account(self):
        src, dst = object(), object()
        meta = dict(uuid="uuid", sid=1, ver="8.4.2", logs=1, fmt="ROW", ro=0)
        target = dict(uuid="other", sid=2, ver="8.4.2")
        calls = []

        def query(db, sql, args=None):
            calls.append((db, sql))
            if sql.startswith("SELECT @@server_uuid AS uuid,"):
                return [meta]
            if sql.startswith("SELECT @@server_id"):
                return [target]
            if sql.startswith("SELECT GET_LOCK"):
                return [{"ok": 1}]
            if sql.startswith("CALL mysql.rds_show_configuration"):
                return [{"name": "binlog retention hours", "value": 48}]
            if sql.startswith("SELECT ssl_type"):
                return [{"ssl_type": "ANY"}]
            if sql.startswith("SELECT @@server_uuid"):
                return [meta]
            return []

        with patch.object(dr, "query", side_effect=query), patch.object(dr, "check_schema"), \
             patch.object(dr, "seed", return_value=("mysql-bin.000001", 10)), \
             patch.object(dr, "verify") as verify, \
             patch.object(dr, "password", return_value="x" * 24) as password:
            dr.run_sql(src, dst, HOST, "10.10.1.11", "test", True, lambda *a: None)
        password.assert_called_once_with("SOL_AZURE_REPL_PASSWORD")
        verify.assert_called_once_with(src, dst, HOST, "uuid")
        self.assertTrue(any(db is src and "soldining_dr_repl" in sql for db, sql in calls))
        for db, sql in calls:
            if db is dst:
                self.assertNotRegex(sql.upper(), r"USER|GRANT|REVOKE")

    def test_existing_channel_without_user_management(self):
        src, dst = object(), object()
        meta = dict(uuid="uuid", sid=1, ver="8.4.2", logs=1, fmt="ROW", ro=0)
        target = dict(uuid="other", sid=2, ver="8.4.2")
        with patch.object(dr, "one", side_effect=[meta, target, {"ok": 1}]), \
             patch.object(dr, "query", return_value=[GOOD]) as query, \
             patch.object(dr, "check_schema"), patch.object(dr, "verify") as verify, \
             patch.object(dr, "password") as password:
            dr.run_sql(src, dst, HOST, "10.10.1.11", "test", True, lambda *a: None)
        query.assert_called_once_with(dst, "SHOW REPLICA STATUS")
        verify.assert_called_once_with(src, dst, HOST, "uuid")
        password.assert_not_called()

    def test_key_vault_uses_existing_admin_and_encodes_password(self):
        import base64
        from contextlib import chdir
        import io
        import json
        import runpy
        import tempfile
        from unittest.mock import MagicMock
        from urllib.parse import urlsplit, unquote

        def response(data):
            return io.BytesIO(json.dumps(data).encode())

        registry = "example.invalid"
        mysql = "lab.mysql.database.azure.com"
        was = dict(DB_USER="soldeskadmin", DB_PASSWORD="sample@/#:$%",
                   AWS_ACCESS_KEY_ID="example", AWS_SECRET_ACCESS_KEY="placeholder",
                   COGNITO_USER_POOL_ID="pool", COGNITO_CLIENT_ID="client",
                   COGNITO_DOMAIN="https://example.invalid")
        ecr = MagicMock()
        ecr.client.return_value.get_authorization_token.return_value = {
            "authorizationData": [{"proxyEndpoint": "https://" + registry,
                                   "authorizationToken": base64.b64encode(b"test:example").decode()}]}
        with tempfile.TemporaryDirectory() as tmp, chdir(tmp), \
             patch.dict(sys.modules, {"boto3": ecr}), \
             patch.object(sys, "argv", ["run", "vault", "id", registry, HOST, mysql]), \
             patch("urllib.request.build_opener") as managed, \
             patch("urllib.request.urlopen", side_effect=[
                 response({"value": json.dumps(was)}), response({"value": json.dumps(was)})]), \
             patch("subprocess.run"):
            managed.return_value.open.return_value = response({"access_token": "mock"})
            runpy.run_path(str(ROOT / "dr/azure/configure-secrets.py"))
            path = Path(".env.was")
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            env = dict(line.split("=", 1) for line in path.read_text().splitlines())
            url = urlsplit(env["DATABASE_URL"])
            self.assertEqual((url.username, url.hostname), ("soldeskadmin", mysql))
            self.assertEqual(unquote(url.password), was["DB_PASSWORD"])
            self.assertEqual(env["DR_SOURCE_HOST"], HOST)
            self.assertEqual({k for k in env if k.startswith("DR_")}, {"DR_SOURCE_HOST"})
            for key, value in was.items():
                if not key.startswith("DB_"):
                    self.assertEqual(env[key], value)
