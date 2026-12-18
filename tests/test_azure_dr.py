"""Offline safety tests. No credentials, network or database writes."""
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "dr/azure"))
import replicate as dr
from dr_readonly import allowed_grants, readable

HOST = "sol-rds-mysql.test.ap-northeast-2.rds.amazonaws.com"
GOOD = dict(Source_User="sol_azure_repl", Source_Host=HOST, Source_Port=3306,
            Source_UUID="uuid", Source_SSL_Allowed="Yes", Replica_SQL_Running="Yes",
            Replica_IO_Running="Yes", Last_SQL_Errno=0, Last_IO_Errno=0,
            Seconds_Behind_Source=0, Read_Source_Log_Pos=342, Exec_Source_Log_Pos=342,
            Source_Log_File="mysql-bin.000001", Relay_Source_Log_File="mysql-bin.000001")
DOWN = dict(GOOD, Replica_IO_Running="Connecting", Last_IO_Errno=2005,
            Seconds_Behind_Source=None)


class AzureDRTests(unittest.TestCase):
    def test_online(self):
        self.assertTrue(readable(GOOD, HOST))
        for field, value in (("Source_UUID", ""), ("Source_User", "admin"), ("Source_Host", "other"),
                             ("Source_SSL_Allowed", "No"), ("Seconds_Behind_Source", 6),
                             ("Seconds_Behind_Source", None), ("Last_SQL_Errno", 1062),
                             ("Replica_SQL_Running", "No"), ("Last_IO_Errno", 1236)):
            self.assertFalse(readable(dict(GOOD, **{field: value}), HOST))

    def test_outage(self):
        self.assertTrue(readable(DOWN, HOST))
        self.assertFalse(readable(DOWN, HOST, False))
        for field, value in (("Exec_Source_Log_Pos", 200), ("Last_IO_Errno", 1045),
                             ("Source_Log_File", "bin.000002"), ("Replica_IO_Running", "No"),
                             ("Replica_SQL_Running", "No"), ("Last_SQL_Errno", 1146)):
            self.assertFalse(readable(dict(DOWN, **{field: value}), HOST))

    def test_reject_writer_or_unknown_role(self):
        grants = ["GRANT SELECT ON soldining.* TO sol_dr_reader@%",
                  "GRANT REPLICATION CLIENT ON *.* TO sol_dr_reader@%"]
        self.assertTrue(allowed_grants(grants))
        self.assertFalse(allowed_grants(grants[:1]))
        for unsafe in ("GRANT INSERT ON soldining.*", "GRANT admin@%", "GRANT SELECT ON *.*"):
            self.assertFalse(allowed_grants(grants + [unsafe + " TO sol_dr_reader@%"]))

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

    def test_dns_separates_write_and_read_health(self):
        dns = ROOT / "infra/aws/stages/service-dns"
        primary, secondary = (dns / "healthcheck.tf").read_text().split(
            'resource "aws_route53_health_check" "secondary"')
        self.assertIn('"/api/ready"', primary)
        self.assertIn('"/api/dr-ready"', secondary)
        self.assertNotIn('"/api/health"', secondary)
        self.assertIn("evaluate_target_health = false", primary)  # direct CloudFront alias
        self.assertIn("default     = true", (dns / "main.tf").read_text())
