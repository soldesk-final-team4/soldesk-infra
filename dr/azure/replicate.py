#!/usr/bin/env python3
"""Seed only an empty Azure Flexible Server, then verify native Data-in replication."""
import argparse
import getpass
import ipaddress
import json
import os
from pathlib import Path
import re
import signal
import socket
import ssl
import subprocess
import sys
import time
import urllib.request
from contextlib import contextmanager, ExitStack


ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "was"))
from dr_readonly import allowed_grants, readable

TABLES = ("restaurants", "menus", "reservations", "restaurant_requests")
REGION = "ap-northeast-2"
SUB = "06163644-fc25-4087-9e04-29dcb55e1d92"
READER = "'sol_dr_reader'@'%'"
CA_URL = f"https://truststore.pki.rds.amazonaws.com/{REGION}/{REGION}-bundle.pem"


class Blocked(Exception):
    pass


def require(ok, reason):
    if not ok:
        raise Blocked(reason)


def query(db, sql, params=None):
    import pymysql
    with db.cursor(pymysql.cursors.DictCursor) as c:
        c.execute(sql, params)
        return c.fetchall()


def one(db, sql, params=None):
    rows = query(db, sql, params)
    require(len(rows) == 1, "Expected one SQL result")
    return rows[0]


def position(db):
    r = one(db, "SHOW BINARY LOG STATUS")
    require(re.fullmatch(r"[\w.-]+\.\d+", r["File"]) and r["Position"] >= 4,
            "Invalid source coordinates")
    return r["File"], r["Position"]


def inventory(db):
    return {r["name"]: r["engine"] for r in query(db, """
        SELECT TABLE_NAME AS name, ENGINE AS engine FROM information_schema.tables
        WHERE TABLE_SCHEMA='soldining'""")}


def check_schema(src, dst, channel):
    expected = {t: "InnoDB" for t in TABLES}
    require(inventory(src) == expected, "Unsupported source schema or storage engine")
    require(inventory(dst) == (expected if channel else {}),
            "Unexpected Azure schema. Never overwrite a nonempty target")
    for db in (src, dst):
        require(not query(db, """SELECT 1 FROM information_schema.triggers
            WHERE trigger_schema='soldining' UNION ALL SELECT 1 FROM information_schema.routines
            WHERE routine_schema='soldining' UNION ALL SELECT 1 FROM information_schema.events
            WHERE event_schema='soldining'"""), "Custom DB objects require a reviewed migration")


def seed(src, dst):
    import pymysql
    # Set the read view between two equal binlog samples. No global RDS lock.
    query(src, "SET SESSION TRANSACTION ISOLATION LEVEL REPEATABLE READ")
    for _ in range(5):
        start = position(src)
        query(src, "START TRANSACTION WITH CONSISTENT SNAPSHOT, READ ONLY")
        for table in TABLES:
            query(src, f"SELECT id FROM {table} LIMIT 0")  # hold metadata locks
        if position(src) == start:
            break
        src.rollback()
    else:
        raise Blocked("Busy source. Pause DDL/writes for snapshot acquisition")
    try:
        check_schema(src, dst, False)
        for table in TABLES:
            ddl = one(src, f"SHOW CREATE TABLE {table}")["Create Table"]
            query(dst, ddl)
        dst.begin()
        for table in TABLES:
            with src.cursor(pymysql.cursors.SSCursor) as read, dst.cursor() as write:
                read.execute(f"SELECT * FROM {table} ORDER BY id")
                fields = ",".join(["%s"] * len(read.description))
                count = 0
                while batch := read.fetchmany(200):
                    write.executemany(f"INSERT INTO {table} VALUES ({fields})", batch)
                    count += len(batch)
                require(one(dst, f"SELECT COUNT(*) AS n FROM {table}")["n"] == count,
                        "Seed count mismatch")
            print(f"Seeded {table}: {count} rows")
        dst.commit()
        return start
    except BaseException:
        dst.rollback()  # DDL commits separately. Never DROP on retry.
        raise
    finally:
        src.rollback()


def verify(src, dst, host, uuid):
    file, pos = position(src)
    for _ in range(60):
        row = one(dst, "SHOW REPLICA STATUS")
        current = row.get("Relay_Source_Log_File") or ""
        if (readable(row, host, False) and row.get("Source_UUID") == uuid
                and current.rpartition(".")[0] == file.rpartition(".")[0]
                and current.rpartition(".")[2].isdigit()
                and (int(current.rpartition(".")[2]), row["Exec_Source_Log_Pos"])
                >= (int(file.rpartition(".")[2]), pos)):
            print(f"Replication verified through {file}:{pos}, lag={row['Seconds_Behind_Source']}s")
            return
        if row.get("Last_SQL_Errno") or row.get("Last_IO_Errno"):
            raise Blocked(f"Replication error IO={row.get('Last_IO_Errno')} SQL={row.get('Last_SQL_Errno')}")
        time.sleep(3)
    raise Blocked("Replication did not reach the source coordinates")


def password(name):
    value = os.environ.get(name) or (getpass.getpass(name + ": ") if sys.stdin.isatty() else "")
    require(value, f"Missing {name}")
    return value


def run_sql(src, dst, host, bastion, ca, bootstrap, recheck):
    meta = one(src, """SELECT @@server_uuid AS uuid, @@server_id AS sid, @@log_bin AS logs,
               @@binlog_format AS fmt, @@read_only AS ro, @@version AS ver""")
    target = one(dst, "SELECT @@server_id AS sid, @@version AS ver, @@server_uuid AS uuid")
    require(all(x["ver"].startswith("8.4.") for x in (meta, target))
            and meta["sid"] != target["sid"] and meta["uuid"] != target["uuid"]
            and meta["logs"] and meta["fmt"] == "ROW" and not meta["ro"],
            "Expected distinct MySQL 8.4 servers and a writable ROW binlog source")
    require(one(dst, "SELECT GET_LOCK('soldesk_seed', 0) AS ok")["ok"] == 1, "Concurrent seed")
    channels = query(dst, "SHOW REPLICA STATUS")
    require(len(channels) <= 1, "Ambiguous replica channels")
    check_schema(src, dst, channels)
    if not channels:
        require(bootstrap, "No replication channel. Use bootstrap-empty only after reviewing the target")
        require(not query(dst, "SELECT 1 FROM mysql.user WHERE user='sol_dr_reader'"),
                "Unexpected existing reader on an empty target")
        reader_pw = password("AZURE_DR_READER_PASSWORD")
        repl_pw = password("SOL_AZURE_REPL_PASSWORD")
        require(16 <= len(repl_pw) <= 32 and repl_pw.isascii() and repl_pw.isprintable()
                and len(reader_pw) >= 16 and reader_pw != repl_pw, "Invalid or reused passwords")
        account = "'sol_azure_repl'@'" + str(ipaddress.IPv4Address(bastion)) + "'"
        recheck()
        config = query(src, "CALL mysql.rds_show_configuration()")
        retention = [r["value"] for r in config if r["name"] == "binlog retention hours"]
        require(len(retention) == 1, "Cannot verify RDS binlog retention")
        if retention[0] in (None, "NULL") or int(retention[0]) < 48:
            query(src, "CALL mysql.rds_set_configuration('binlog retention hours',48)")
        query(src, f"CREATE USER IF NOT EXISTS {account} IDENTIFIED BY %s REQUIRE SSL", (repl_pw,))
        require(one(src, "SELECT ssl_type FROM mysql.user WHERE user='sol_azure_repl' AND host=%s",
                    (bastion,))["ssl_type"] in ("ANY", "X509", "SPECIFIED"), "Require TLS on source")
        recheck(repl_pw)
        query(src, f"GRANT REPLICATION SLAVE, REPLICATION CLIENT ON *.* TO {account}")
        file, pos = seed(src, dst)
        recheck()
        require(one(src, "SELECT @@server_uuid AS uuid")["uuid"] == meta["uuid"], "Source changed during seed")
        query(dst, """CALL mysql.az_replication_change_master(
              %s,'sol_azure_repl',%s,3306,%s,%s,%s)""", (host, repl_pw, file, pos, ca))
        query(dst, "CALL mysql.az_replication_start()")
    verify(src, dst, host, meta["uuid"])
    recheck()
    if not channels:
        query(dst, "CREATE USER 'sol_dr_reader'@'%%' IDENTIFIED BY %s REQUIRE SSL",
              (reader_pw,))
        query(dst, f"GRANT SELECT ON soldining.* TO {READER}")
        query(dst, f"GRANT REPLICATION CLIENT ON *.* TO {READER}")
    grants = query(dst, f"SHOW GRANTS FOR {READER}")
    require(allowed_grants(next(iter(r.values())) for r in grants), "Reader grants unsafe")
    require(one(dst, "SELECT ssl_type FROM mysql.user WHERE user='sol_dr_reader' AND host='%'")["ssl_type"]
            in ("ANY", "X509", "SPECIFIED"), "Azure reader must require TLS")
    print("Azure reader grants verified")


def cli(*args):
    return json.loads(subprocess.check_output([*args, "--output", "json"], timeout=240))


def source_ip():
    return subprocess.check_output(
        ["bash", str(ROOT / "infra/azure/scripts/resolve-aws-rds-ip.sh"), "required"],
        text=True, timeout=120).strip()


def azure_target(rds_ip, server):
    require(cli("az", "account", "show")["id"] == SUB, "Wrong Azure subscription")
    mysql = cli("az", "mysql", "flexible-server", "show", "-g", "soldesk-rg", "-n", server)
    host = mysql["fullyQualifiedDomainName"]
    require(re.fullmatch(r"[a-z0-9-]+\.mysql\.database\.azure\.com", host)
            and mysql["state"] == "Ready"
            and (mysql.get("highAvailability") or {}).get("mode") in ("Disabled", None)
            and (mysql.get("network") or {}).get("delegatedSubnetResourceId"),
            "Expected a ready VNet-integrated non-HA Flexible Server")
    route = cli("az", "network", "route-table", "route", "show", "-g", "soldesk-rg",
                "--route-table-name", "SOL-db-dr-rt", "-n", "aws-rds-via-sol-dr-app")
    require(route["addressPrefix"] == rds_ip + "/32" and route["nextHopType"] == "VirtualAppliance"
            and route["nextHopIpAddress"] == "10.20.11.4", "Run Azure sync-rds-plan and sync-rds")
    script = f"""#!/bin/bash
set -euo pipefail
/usr/local/sbin/sol-azure-local-routing verify >/dev/null
test "$(sysctl -n net.ipv4.ip_forward)" = 1
ip -4 route get {rds_ip} | grep -qw tailscale0
timeout 8 bash -c 'true >/dev/tcp/{rds_ip}/3306'
ip=$(getent ahostsv4 {host} | awk '{{print $1}}' | sort -u)
echo "SOL_TARGET=$ip"
"""
    data = cli("az", "vm", "run-command", "invoke", "-g", "soldesk-rg", "-n", "SOL-DR-app-vm",
               "--command-id", "RunShellScript", "--scripts", script)
    result = "\n".join(i.get("message", "") for i in data["value"])
    matches = re.findall(r"(?m)^SOL_TARGET=([0-9.]+)\r?$", result)
    require(len(matches) == 1 and ipaddress.ip_address(matches[0]) in ipaddress.ip_network("10.20.21.0/24"),
            "Azure route, TCP/3306, or private MySQL DNS check failed")
    return host, matches[0]


@contextmanager
def tunnel(instance, dest):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    args = {"host": [dest], "portNumber": ["3306"], "localPortNumber": [str(port)]}
    proc = subprocess.Popen(["aws", "ssm", "start-session", "--target", instance,
                             "--document-name", "AWS-StartPortForwardingSessionToRemoteHost",
                             "--parameters", json.dumps(args)], start_new_session=True,
                            stdout=subprocess.DEVNULL)
    try:
        for _ in range(60):
            require(proc.poll() is None, "SSM session failed. Check IAM and session-manager-plugin")
            try:
                sock = socket.create_connection(("127.0.0.1", port), timeout=2)
            except OSError:
                time.sleep(0.5)
                continue
            with sock:
                yield sock
            return
        raise Blocked("SSM forwarding timeout")
    finally:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGTERM)
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                os.killpg(proc.pid, signal.SIGKILL)
                proc.wait()


@contextmanager
def connect(instance, dest, host, user, pw, ca=None, schema="soldining"):
    import pymysql
    # Forward only TCP. The MySQL TLS SNI and certificate name stay the real FQDN.
    ctx = ssl.create_default_context(cadata=ca)
    with tunnel(instance, dest) as sock:
        db = pymysql.connect(host=host, user=user, password=pw, database=schema, ssl=ctx,
                             autocommit=True, defer_connect=True, read_timeout=90, write_timeout=90)
        sock.settimeout(30)
        db.connect(sock=sock)
        with db:
            require(one(db, "SHOW SESSION STATUS LIKE 'Ssl_cipher'")["Value"], "TLS required")
            query(db, "SET SESSION time_zone='+00:00'")
            yield db


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("operation", choices=["verify", "bootstrap-empty"])
    parser.add_argument("--server", default=os.getenv("AZURE_MYSQL_SERVER_NAME", "sol-dining-dr"))
    args = parser.parse_args()
    os.environ.update(AWS_ACCOUNT_ID="350353785437", AWS_REGION=REGION, AWS_DEFAULT_REGION=REGION,
                      AWS_PAGER="")
    ip = source_ip()
    rds, = cli("aws", "rds", "describe-db-instances", "--db-instance-identifier",
               "sol-rds-mysql")["DBInstances"]
    host = rds["Endpoint"]["Address"]
    require(host.endswith(f".{REGION}.rds.amazonaws.com") and rds["BackupRetentionPeriod"] > 0,
            "Expected RDS with backups")
    nodes = cli("aws", "ec2", "describe-instances", "--filters",
                "Name=tag:Name,Values=SOL-bastion-EC2", "Name=instance-state-name,Values=running",
                "--query", "Reservations[].Instances[]")
    require(len(nodes) == 1 and nodes[0]["VpcId"] == rds["DBSubnetGroup"]["VpcId"],
            "Cannot identify a unique bastion in the RDS VPC")
    instance, bastion = nodes[0]["InstanceId"], nodes[0]["PrivateIpAddress"]
    az_host, target = azure_target(ip, args.server)
    print(f"Verified Azure VM → {ip}:3306. SSM transit via {instance} → {az_host}")
    with urllib.request.urlopen(CA_URL, timeout=15) as response:
        ca = response.read().decode("ascii")
    creds = json.loads(cli("aws", "secretsmanager", "get-secret-value", "--secret-id",
                           rds["MasterUserSecret"]["SecretArn"])["SecretString"])
    admin = password("AZURE_MYSQL_ADMIN_PASSWORD")

    def recheck(pw=None):
        require(source_ip() == ip, "Source changed. Stop and review topology")
        if pw:
            with connect(instance, ip, host, "sol_azure_repl", pw, ca, None) as test:
                require(one(test, "SELECT CURRENT_USER() AS u")["u"] == "sol_azure_repl@" + bastion,
                        "Replication account does not match the SNAT address")

    with ExitStack() as stack:
        src = stack.enter_context(connect(instance, ip, host, creds["username"], creds["password"], ca))
        dst = stack.enter_context(connect(instance, target, az_host, "soldeskadmin", admin))
        run_sql(src, dst, host, bastion, ca, args.operation == "bootstrap-empty", recheck)


if __name__ == "__main__":
    try:
        main()
    except Blocked as exc:
        sys.exit(str(exc))
    except Exception as exc:
        # Driver/CLI errors can contain SQL, rows or credentials.
        code = exc.args[0] if exc.args and isinstance(exc.args[0], int) else "unknown"
        sys.exit(f"DR operation failed: {type(exc).__name__} ({code}). Check routing, TLS and grants.")
