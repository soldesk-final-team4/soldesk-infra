#!/usr/bin/env bash
# Azure VM Run Command: read-only service, network and DB inspection.
# Do not print environment, Docker inspect JSON, credentials or application rows.
set -uo pipefail
echo "=== VM services ==="
for service in docker tailscaled; do
  printf '%s: ' "$service"
  systemctl is-active "$service" 2>/dev/null || true
done
printf 'IPv4 forwarding: '
sysctl -n net.ipv4.ip_forward
echo "=== Azure local DB routing ==="
if systemctl is-enabled --quiet sol-azure-local-routing.service &&
   systemctl is-active --quiet sol-azure-local-routing.service &&
   /usr/local/sbin/sol-azure-local-routing verify; then
  echo 'LOCAL_ROUTING_CHECK=OK'
else
  echo 'LOCAL_ROUTING_CHECK=FAILED'
fi
ip -4 route get 10.20.21.4 || true
echo "=== Tailscale routes to AWS ==="
ip -4 route show table 52 2>/dev/null | grep -E '10\.10\.' | head -n 6 || true
echo "=== WEB/WAS containers ==="
docker ps -a --filter name=sol-web --filter name=sol-was \
  --format '{{.Names}} {{.Status}} {{.Image}}' 2>/dev/null || true
for path in / /api/health /api/dr-ready /api/restaurants; do
  code=$(curl -s --max-time 12 -o /dev/null -w '%{http_code}' "http://127.0.0.1$path") || code=000
  echo "VM HTTP $path: $code"
done
if [[ "$(docker inspect --format '{{.State.Running}}' sol-was 2>/dev/null)" != true ]]; then
  echo 'DB_CHECK_UNAVAILABLE: sol-was not running'
  exit 1
fi

docker exec -i sol-was python - <<'PY'
from sqlalchemy import create_engine, text
from db_config import database_settings

def code(exc):
    args = getattr(getattr(exc, "orig", exc), "args", ())
    return args[0] if args and isinstance(args[0], int) else "unknown"

try:
    url, args = database_settings(False)
    print(f"DB host: {url.host}; schema: {url.database}")
    if not url.host or not url.host.endswith(".mysql.database.azure.com"):
        raise ValueError("non Azure DB target")
    with create_engine(url, connect_args=args).connect() as conn:
        ro, sro = conn.execute(text("SELECT @@read_only, @@super_read_only")).one()
        print(f"DB connected; read_only={ro}; super_read_only={sro}")
        table_ok = True
        for table in ("restaurants", "menus", "reservations"):
            try:
                n = conn.execute(text(f"SELECT COUNT(*) FROM {table}")).scalar()
                print(f"{table} rows: {n}")
            except Exception as exc:
                table_ok = False
                print(f"{table} unavailable: {type(exc).__name__}, code={code(exc)}")
        print("DB_READ_CHECK=OK" if table_ok else "DB_READ_CHECK=FAILED")
        replication_ok = False
        for statement in ("SHOW REPLICA STATUS", "SHOW SLAVE STATUS"):
            try:
                rows = conn.execute(text(statement)).mappings().all()
                if not rows:
                    print("REPLICATION_STATUS_EMPTY: confirm with Azure MySQL administrator")
                if len(rows) == 1:
                    r = rows[0]
                    lag = r.get("Seconds_Behind_Source", r.get("Seconds_Behind_Master"))
                    io = r.get("Replica_IO_Running", r.get("Slave_IO_Running"))
                    sql = r.get("Replica_SQL_Running", r.get("Slave_SQL_Running"))
                    replication_ok = (io == "Yes" and sql == "Yes"
                                      and lag is not None and int(lag) <= 5
                                      and r.get("Last_IO_Errno") == 0
                                      and r.get("Last_SQL_Errno") == 0)
                for r in rows:
                    for new, old in [
                        ("Source_Host", "Master_Host"),
                        ("Replica_IO_Running", "Slave_IO_Running"),
                        ("Replica_SQL_Running", "Slave_SQL_Running"),
                        ("Seconds_Behind_Source", "Seconds_Behind_Master"),
                        ("Last_IO_Errno", "Last_IO_Errno"),
                        ("Last_SQL_Errno", "Last_SQL_Errno"),
                    ]:
                        print(f"{new}: {r.get(new, r.get(old, 'unknown'))}")
                break
            except Exception as exc:
                if statement == "SHOW REPLICA STATUS" and code(exc) == 1064:
                    continue
                print(f"REPLICATION_STATUS_UNAVAILABLE: admin check required, code={code(exc)}")
                break
        print("REPLICATION_CHECK=OK" if replication_ok else "REPLICATION_CHECK=NOT_VERIFIED")
except Exception as exc:
    print(f"DB_CONNECTION_OR_CONFIG_FAILED: {type(exc).__name__}, code={code(exc)}")
    raise SystemExit(1)
PY
