#!/bin/bash
# Runs on the existing MySQL EC2 through SSM, as root.
set -euo pipefail
umask 077
: "${AWS_REGION:?}" "${RDS_HOST:?}" "${APP_SECRET_ARN:?}" "${REPLICA_IP:?}"
MODE=${MODE:-preflight}
[[ "$MODE" == preflight || "$MODE" == promote ]]
BASE=/opt/sol-mysql
CONTAINER=sol-mysql-replica
fail() { echo "ERROR: $*" >&2; exit 1; }
exec 9>"$BASE/replication.lock"
flock -n 9 || fail 'Replication or promotion is running.'
[[ -f "$BASE/bootstrap-complete" && -s "$BASE/replication-complete" ]] || fail 'Replica initialization incomplete.'
[[ ! -e "$BASE/promotion-started" ]] || fail 'Previous promotion exists; manual recovery required.'
mysql_local() {
    docker exec -i "$CONTAINER" mysql --defaults-extra-file=/run/secrets/mysql-client.cnf "$@"
}
field() { awk -v k="$1" '$1 == k ":" {print $2; exit}' <<< "$STATUS"; }
STATUS=$(mysql_local -e 'SHOW REPLICA STATUS\G')
[[ -n "$STATUS" ]] || fail 'No replication channel.'
[[ "$(field Source_Host)" == "$RDS_HOST" && "$(field Source_UUID)" == "$(cat "$BASE/replication-complete")" ]] || fail 'Unexpected source identity.'
[[ "$(field Replica_SQL_Running)" == Yes && "$(field Last_SQL_Errno)" == 0 ]] || fail 'Replica applier unhealthy.'
[[ "$(mysql_local -N -B -e 'SELECT @@server_id,@@read_only,@@super_read_only,@@log_bin;')" == $'2002\t1\t1\t1' ]] || fail 'Unexpected replica role.'

# Verify the existing application Secret and TLS before making changes.
WORK=$(mktemp -d)
REMOTE_TMP=''
cleanup() {
    if [[ -n "$REMOTE_TMP" ]]; then docker exec "$CONTAINER" rm -rf "$REMOTE_TMP" >/dev/null 2>&1 || true; fi
    rm -rf "$WORK"
}
trap cleanup EXIT
aws secretsmanager get-secret-value --region "$AWS_REGION" --secret-id "$APP_SECRET_ARN" \
    --query SecretString --output text | python3 -c '
import json, sys
s = json.load(sys.stdin)
if s["host"] != sys.argv[1] or s["username"] != "soldining_app" or s.get("dbname") != "soldining" or int(s["port"]) != 3306 or not s.get("ca_pem"):
    raise SystemExit("Unexpected replica app secret")
print("[client]\nuser=soldining_app\npassword=" + json.dumps(s["password"]))
' "$REPLICA_IP" > "$WORK/client.cnf"
REMOTE_TMP=$(docker exec "$CONTAINER" mktemp -d /tmp/sol-promote.XXXXXX)
docker cp "$WORK/client.cnf" "$CONTAINER:$REMOTE_TMP/client.cnf"
docker exec "$CONTAINER" chmod 600 "$REMOTE_TMP/client.cnf"
app_mysql() {
    docker exec "$CONTAINER" mysql --defaults-extra-file="$REMOTE_TMP/client.cnf" \
        --host="$REPLICA_IP" --port=3306 --protocol=TCP --ssl-mode=VERIFY_IDENTITY \
        --ssl-ca=/etc/sol-tls/ca.pem --connect-timeout=10 --database=soldining "$@"
}
app_mysql -e 'SELECT COUNT(*) FROM restaurants;' >/dev/null
if [[ "$MODE" == preflight ]]; then

    STATUS=$(mysql_local -e 'SHOW REPLICA STATUS\G')

    [[ "$(field Replica_IO_Running)" == Yes ]] ||
        fail 'Replica IO thread is not running.'

    [[ "$(field Replica_SQL_Running)" == Yes ]] ||
        fail 'Replica SQL thread is not running.'

    [[ "$(field Last_IO_Errno)" == 0 ]] ||
        fail 'Replication IO error detected.'

    [[ "$(field Last_SQL_Errno)" == 0 ]] ||
        fail 'Replication SQL error detected.'

    LAG=$(field Seconds_Behind_Source)

    [[ "$LAG" =~ ^[0-9]+$ ]] ||
        fail 'Replication lag is unknown.'

    (( LAG <= 5 )) ||
        fail "Replication lag too high: $LAG seconds."

    echo "Replication lag: $LAG seconds"
    echo 'Replica preflight SUCCESS'

    exit 0

fi

# The caller must have verified that RDS is quarantined AND stopped.
touch "$BASE/promotion-started"
mysql_local -e 'STOP REPLICA IO_THREAD;'
STATUS=$(mysql_local -e 'SHOW REPLICA STATUS\G')
FILE=$(field Source_Log_File)
POS=$(field Read_Source_Log_Pos)
[[ "$(field Replica_IO_Running)" == No && "$FILE" =~ ^[a-zA-Z0-9._-]+$ && "$POS" =~ ^[0-9]+$ ]] || fail 'Invalid receiver checkpoint.'
WAIT=$(mysql_local -N -B -e "SELECT SOURCE_POS_WAIT('$FILE', $POS, 120);")
[[ "$WAIT" =~ ^[0-9]+$ ]] || fail 'Received relay log not fully applied.'
# Also wait for the applier to report exhaustion (including parallel workers).
DRAINED=false
for _ in $(seq 1 30); do
    STATUS=$(mysql_local -e 'SHOW REPLICA STATUS\G')
    [[ "$(field Replica_SQL_Running)" == Yes && "$(field Last_SQL_Errno)" == 0 ]] || fail 'Applier failed during drain.'
    if [[ "$(field Relay_Source_Log_File)" == "$FILE" && "$(field Exec_Source_Log_Pos)" == "$POS" && "$STATUS" == *'read all relay log'* ]]; then
        DRAINED=true; break
    fi
    sleep 2
done
[[ "$DRAINED" == true ]] || fail 'Relay log drain unconfirmed.'
mysql_local -e 'STOP REPLICA;'
STATUS=$(mysql_local -e 'SHOW REPLICA STATUS\G')
[[ "$(field Replica_IO_Running)" == No && "$(field Replica_SQL_Running)" == No && "$(field Last_SQL_Errno)" == 0 && "$(field Relay_Source_Log_File)" == "$FILE" && "$(field Exec_Source_Log_Pos)" == "$POS" ]] || fail 'Final replication checkpoint mismatch.'
printf '%s\n' "$STATUS" > "$BASE/pre-promotion-status.txt"
printf 'Received/applied source position: %s %s\n' "$FILE" "$POS"
mysql_local -e 'RESET REPLICA ALL;'

# EC2가 쓰기 가능한 Primary로 전환되기 이전 위치
mysql_local -N -B -e 'SHOW BINARY LOG STATUS;' \
    > "$BASE/promotion-binlog-position.txt"

test -s "$BASE/promotion-binlog-position.txt"

mysql_local -e '
    SET PERSIST super_read_only=OFF;
    SET PERSIST read_only=OFF;
'


[[ -z "$(mysql_local -e 'SHOW REPLICA STATUS\G')" ]] || fail 'Replication channel remains.'
[[ "$(mysql_local -N -B -e 'SELECT @@read_only,@@super_read_only;')" == $'0\t0' ]] || fail 'Primary not writable.'
# Check SQL write authorization without committing a change to business data.
app_mysql -e 'START TRANSACTION; UPDATE reservations SET status=status WHERE 1=0; ROLLBACK;'
touch "$BASE/primary-promoted"
echo 'Replica promotion SUCCESS'
