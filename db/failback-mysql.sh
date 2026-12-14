#!/bin/bash
# Executed on the existing MySQL EC2 via AWS-RunShellScript, as root.
set -Eeuo pipefail
umask 077
: "${AWS_REGION:?}" "${RDS_HOST:?}" "${REPLICA_IP:?}" "${RDS_SECRET_ARN:?}" "${RDS_APP_SECRET_ARN:?}" "${FORWARD_SECRET:?}" "${REVERSE_SECRET:?}" "${MODE:?}" "${RUN_ID:?}"
BASE=/opt/sol-mysql
CONTAINER=sol-mysql-replica
CA=/etc/sol-tls/rds-global-bundle.pem
MARKER=$BASE/failback-prepare-started
READY=$BASE/failback-reverse-ready
FENCED=$BASE/failback-fenced
REVIEW_MARKER=$BASE/failback-review-ready
PENDING_REVIEW=$BASE/failback-snapshot-pending
SNAPSHOT_PROOF=${SNAPSHOT_PROOF:-}
APPROVED_RUN_ID=${APPROVED_RUN_ID:-}
fail() { echo "ERROR: $*" >&2; exit 1; }
[[ "$RDS_HOST" =~ ^[a-zA-Z0-9.-]+$ && "$RUN_ID" =~ ^[0-9]+-[0-9]+$ ]] || fail 'Invalid arguments.'
python3 -c 'import ipaddress,sys; ipaddress.IPv4Address(sys.argv[1])' "$REPLICA_IP"
exec 9>"$BASE/replication.lock"
flock -n 9 || fail 'Another DB operation is running.'
[[ -f "$BASE/bootstrap-complete" ]] || fail 'EC2 bootstrap not complete.'
WORK=$(mktemp -d)
CTMP=''
cleanup() {
    if [[ -n "$CTMP" ]]; then docker exec "$CONTAINER" rm -rf "$CTMP" >/dev/null 2>&1 || true; fi
    rm -rf "$WORK"
}
trap cleanup EXIT
sm() { aws secretsmanager "$@" --region "$AWS_REGION" --no-cli-pager; }
local_mysql() { docker exec -i "$CONTAINER" mysql --defaults-extra-file=/run/secrets/mysql-client.cnf "$@"; }
local_dump() { docker exec "$CONTAINER" mysqldump --defaults-extra-file=/run/secrets/mysql-client.cnf "$@"; }
local_val() { local_mysql -N -B -e "$1"; }
setup_rds() {
    sm get-secret-value --secret-id "$RDS_SECRET_ARN" --query SecretString --output text |
      python3 -c 'import json,sys; s=json.load(sys.stdin); print("[client]\nuser="+json.dumps(s["username"])+"\npassword="+json.dumps(s["password"]))' > "$WORK/rds.cnf"
    CTMP=$(docker exec "$CONTAINER" mktemp -d /tmp/sol-failback.XXXXXX)
    docker cp "$WORK/rds.cnf" "$CONTAINER:$CTMP/rds.cnf"
    docker exec "$CONTAINER" chmod 600 "$CTMP/rds.cnf"
}
rds_mysql() { docker exec -i "$CONTAINER" mysql --defaults-extra-file="$CTMP/rds.cnf" --host="$RDS_HOST" --port=3306 --ssl-mode=VERIFY_IDENTITY --ssl-ca="$CA" --connect-timeout=10 "$@"; }
rds_dump() {
    docker exec "$CONTAINER" mysqldump \
        --defaults-extra-file="$CTMP/rds.cnf" \
        --host="$RDS_HOST" \
        --port=3306 \
        --ssl-mode=VERIFY_IDENTITY \
        --ssl-ca="$CA" \
        "$@"
}
rds_val() { rds_mysql -N -B -e "$1"; }
field() { awk -v k="$2" '$1 == k ":" {print $2; exit}' <<< "$1"; }
no_channel() {
    local fn=$1 result
    result=$($fn -e 'SHOW REPLICA STATUS\G') || fail 'Cannot inspect replication channel.'
    [[ -z "$result" ]] || fail 'Unexpected existing replication channel.'
}
show_status() {
    if [[ -z "$1" ]]; then echo '(no replication channel)'; return; fi
    grep -E '^[[:space:]]*(Source_Host|Source_UUID|Source_User|Replica_IO_Running|Replica_SQL_Running|Seconds_Behind_Source|Source_Log_File|Read_Source_Log_Pos|Relay_Source_Log_File|Exec_Source_Log_Pos|Last_IO_Errno|Last_SQL_Errno|Replicate_Do_DB|Replicate_Wild_Do_Table|Source_SSL_Allowed|Source_SSL_Verify_Server_Cert):' <<< "$1"
}
local_status() {
    echo '===== EC2 ====='
    local_mysql -e 'SELECT @@version,@@server_uuid,@@server_id,@@read_only,@@super_read_only,@@log_bin,@@binlog_expire_logs_seconds; SHOW BINARY LOG STATUS;'
    show_status "$(local_mysql -e 'SHOW REPLICA STATUS\G')"
    for f in promotion-started primary-promoted replication-complete failback-prepare-started failback-reverse-ready failback-fenced failback-review-ready; do
        if [[ -e "$BASE/$f" ]]; then echo "Marker: $f"; fi
    done
    if [[ -s "$REVIEW_MARKER" ]]; then
        read -r review_id _ _ _ _ proof < "$REVIEW_MARKER"
        if [[ "$proof" =~ ^[0-9a-f]{64}$ ]]; then
            echo "Review snapshot: sol-failback-review-$review_id"
        elif [[ ! -e "$MARKER" ]]; then
            echo 'Legacy review. Run a new review with a snapshot before prepare.'
        fi
        echo "Review ID: $review_id"
    fi
    if [[ -s "$PENDING_REVIEW" && ! -e "$REVIEW_MARKER" ]]; then
        echo 'No completed review. Inspect the last snapshot operation before starting another review.'
    fi
    if [[ -s "$MARKER" ]]; then echo "Seed run ID: $(cat "$MARKER")"; fi
}
primary_guard() {
    [[ -e "$BASE/promotion-started" && -e "$BASE/primary-promoted" ]] || fail 'No completed promotion marker.'
    [[ "$(local_val 'SELECT @@server_id,@@read_only,@@super_read_only,@@log_bin;')" == $'2002\t0\t0\t1' ]] || fail 'EC2 is not writable primary.'
    no_channel local_mysql
}
new_cycle_guard() {
    primary_guard
    [[ ! -e "$MARKER" && ! -e "$READY" && ! -e "$FENCED" ]] || fail 'Previous failback attempt exists; inspect instead of reseeding.'
}
if [[ "$MODE" == guard ]]; then new_cycle_guard; echo 'EC2 primary guard OK'; exit 0; fi
if [[ "$MODE" == local-status ]]; then local_status; exit 0; fi
setup_rds
EC2_UUID=$(local_val 'SELECT @@server_uuid;')
RDS_UUID=$(rds_val 'SELECT @@server_uuid;')
[[ -n "$EC2_UUID" && -n "$RDS_UUID" && "$EC2_UUID" != "$RDS_UUID" ]] || fail 'Source and target identity not distinct.'
[[ "$(local_val 'SELECT @@server_id;')" == 2002 && "$(rds_val 'SELECT @@server_id;')" != 2002 ]] || fail 'Wrong DB server.'
# Sample a failed interval for diagnostics. Never print event payloads, queries
# or table names. This output is bounded and cannot authorize any operation.
review_diagnostics() {
    local rid uuid src pos rest dst end prefix num last i file first
    [[ -s "$REVIEW_MARKER" && ! -e "$MARKER" ]] || return 0
    read -r rid uuid src pos rest < "$REVIEW_MARKER" || return 0
    [[ "$uuid" == "$RDS_UUID" && "$src" =~ ^([a-zA-Z0-9._-]+)[.]([0-9]{6,10})$ ]] || return 0
    prefix=${BASH_REMATCH[1]} num=$((10#${BASH_REMATCH[2]}))
    [[ "$pos" =~ ^[0-9]{1,10}$ && "$rid" =~ ^[0-9]+-[0-9]+$ ]] || return 0
    read -r dst end rest <<< "$(rds_val 'SHOW BINARY LOG STATUS;')"
    [[ "${dst%.*}" == "$prefix" && "${dst##*.}" =~ ^[0-9]{6,10}$ && "$end" =~ ^[0-9]+$ ]] || return 0
    [[ "$src:$pos" != "$dst:$end" ]] || return 0
    last=$((10#${dst##*.}))
    echo "Review $rid: $src:$pos -> $dst:$end (sample only, up to 4 files x 16 events)"
    for ((i=num; i<=last && i<num+4; i++)); do
        printf -v file '%s.%06d' "$prefix" "$i"
        first=4
        if (( i == num )); then first=$pos; fi
        if ! rds_mysql --quick -N -B -e "SHOW BINLOG EVENTS IN '$file' FROM $first LIMIT 16;" 2>/dev/null |
            awk -F '\t' -v f="$file" '
              NF==6 && $1==f && $2~/^[0-9]+$/ && $3~/^[A-Za-z0-9_]+$/ && $5~/^[0-9]+$/ {
                scope=""
                if ($3=="Table_map") {
                    if ($6 ~ /^table_id: [0-9]+ \(soldining\./) scope=" [soldining]"
                    else if ($6 ~ /^table_id: [0-9]+ \(mysql\./) scope=" [mysql]"
                    else scope=" [other/unknown]"
                }
                print f ":" $2 "-" $5, $3 scope
              }'; then
            echo "Could not inspect $file. Check log retention and read permissions."
        fi
    done
    return 0
}
if [[ "$MODE" == status ]]; then
    local_status
    echo '===== RDS ====='
    rds_mysql -e 'SELECT @@version,@@server_uuid,@@server_id,@@read_only,@@super_read_only,@@log_bin; SHOW BINARY LOG STATUS;'
    show_status "$(rds_mysql -e 'SHOW REPLICA STATUS\G')"
    # One machine-readable line for the job summary. Never print a DSN or credential here.
    ec2_patch=$(local_val 'SELECT VERSION();' | grep -oE '^8\.4\.[0-9]+') || ec2_patch=unknown
    rds_patch=$(rds_val 'SELECT VERSION();' | grep -oE '^8\.4\.[0-9]+') || rds_patch=unknown
    echo "MySQL patches: EC2=$ec2_patch RDS=$rds_patch"
    if [[ "$ec2_patch" == unknown || "$rds_patch" != "$ec2_patch" ]]; then
        echo 'Failback blocked: verify MySQL patches before review.'
    fi
    review_diagnostics
    exit 0
fi
[[ -s "$BASE/replication-complete" && "$(cat "$BASE/replication-complete")" == "$RDS_UUID" ]] ||
    fail 'RDS UUID differs from the original replication source. Inspect before recovery.'
# Conservative policy for a two-way topology: identical MySQL 8.4 patch versions.
EC2_VER=$(local_val 'SELECT VERSION();')
RDS_VER=$(rds_val 'SELECT VERSION();')
[[ "$EC2_VER" =~ ^8\.4\.[0-9]+ && "$RDS_VER" =~ ^8\.4\.[0-9]+ ]] || fail 'Both databases must use MySQL 8.4.'
[[ "$(grep -oE '^8\.4\.[0-9]+' <<< "$EC2_VER")" == "$(grep -oE '^8\.4\.[0-9]+' <<< "$RDS_VER")" ]] ||
    fail "Patch version mismatch: EC2=$EC2_VER RDS=$RDS_VER. Keep EC2 primary, check the upgrade path for the isolated RDS, then run a fresh review. Do not downgrade a live DB."
[[ "$(local_val 'SELECT @@log_bin,@@binlog_format;')" == $'1\tROW' && "$(rds_val 'SELECT @@log_bin,@@binlog_format;')" == $'1\tROW' ]] || fail 'Both servers need ROW binlogs.'
wait_ro() {
    local expected=$1 i
    for i in $(seq 1 60); do
        if [[ "$(rds_val 'SELECT @@read_only;')" == "$expected" ]]; then return; fi
        sleep 5
    done
    fail "RDS read_only=$expected not applied."
}
check_schema() {
    local fn=$1 actual
    actual=$($fn "SELECT CONCAT(TABLE_NAME, ':', ENGINE) FROM information_schema.tables WHERE TABLE_SCHEMA='soldining' ORDER BY TABLE_NAME;")
    [[ "$actual" == $'menus:InnoDB\nreservations:InnoDB\nrestaurant_requests:InnoDB\nrestaurants:InnoDB' ]] || fail 'Unexpected business schema or non-InnoDB tables.'
    [[ "$($fn "SELECT COUNT(DISTINCT TABLE_NAME) FROM information_schema.statistics WHERE TABLE_SCHEMA='soldining' AND INDEX_NAME='PRIMARY';")" == 4 ]] || fail 'Missing primary key; deterministic comparison not supported.'
    [[ "$($fn "SELECT COUNT(*) FROM information_schema.triggers WHERE TRIGGER_SCHEMA='soldining';")" == 0 && "$($fn "SELECT COUNT(*) FROM information_schema.routines WHERE ROUTINE_SCHEMA='soldining';")" == 0 && "$($fn "SELECT COUNT(*) FROM information_schema.events WHERE EVENT_SCHEMA='soldining';")" == 0 ]] || fail 'Unexpected triggers/routines/events; review dump strategy.'
}
read_coord() {
    local fn=$1 result extra
    result=$($fn 'SHOW BINARY LOG STATUS;')
    IFS=$'\t' read -r LOG_FILE LOG_POS extra <<< "$result"
    [[ "$LOG_FILE" =~ ^[a-zA-Z0-9._-]+$ && "$LOG_POS" =~ ^[0-9]+$ ]] || fail 'Invalid binlog coordinate.'
}
verify_source_position() {
    local file=$1 pos=$2
    [[ "$file" =~ ^[a-zA-Z0-9._-]+$ && "$pos" =~ ^[1-9][0-9]*$ && "$pos" -ge 4 ]] ||
        fail 'Invalid baseline coordinate.'
    local_mysql -N -B -e 'SHOW BINARY LOGS;' |
        awk -v f="$file" -v p="$pos" '$1==f && $2+0>=p+0 {found=1} END {exit !found}' ||
        fail 'Source binlog unavailable.'
}
single_channel() {
    [[ $(grep -cE '^[[:space:]]*Source_Host:' <<< "$1") == 1 ]] ||
        fail 'Expected exactly one replication channel.'
}
wait_pos() {
    local fn=$1 file=$2 pos=$3 result
    result=$($fn "SELECT SOURCE_POS_WAIT('$file',$pos,120);")
    [[ "$result" =~ ^[0-9]+$ ]] || fail "SOURCE_POS_WAIT failed ($result)."
}
healthy() {
    local s=$1 host=$2 uuid=$3 user=$4 lag
    lag=$(field "$s" Seconds_Behind_Source)
    [[ $(field "$s" Source_Host) == "$host" && $(field "$s" Source_UUID) == "$uuid" &&
       $(field "$s" Source_User) == "$user" && $(field "$s" Replica_IO_Running) == Yes &&
       $(field "$s" Replica_SQL_Running) == Yes && $(field "$s" Last_IO_Errno) == 0 &&
       $(field "$s" Last_SQL_Errno) == 0 && $(field "$s" Source_SSL_Allowed) == Yes &&
       $(field "$s" Replicate_Wild_Do_Table) == 'soldining.%' && "$lag" =~ ^[0-9]+$ ]] && (( lag <= 10 ))
}
wait_healthy() {
    local fn=$1 host=$2 uuid=$3 user=$4 s i
    for i in $(seq 1 60); do
        s=$($fn -e 'SHOW REPLICA STATUS\G')
        single_channel "$s"
        if healthy "$s" "$host" "$uuid" "$user"; then
            if [[ "$fn" == local_mysql ]]; then
                [[ $(field "$s" Source_SSL_Verify_Server_Cert) == Yes && $(field "$s" Replicate_Do_DB) == soldining ]] || fail 'Forward TLS/filter mismatch.'
            fi
            show_status "$s"; return
        fi
        if (( i % 6 == 0 )); then show_status "$s"; fi
        sleep 5
    done
    show_status "$s"; fail 'Replication did not become healthy.'
}
# Normalize equivalent MySQL DDL representations.
normalize_schema() {
    # shellcheck disable=SC2016
    sed -E \
      -e 's/AUTO_INCREMENT=[0-9]+ ?//g' \
      -e 's/^([[:space:]]*`[^`]+`[[:space:]]+(varchar\([0-9]+\)|text)[[:space:]]+)CHARACTER SET utf8mb4 (COLLATE utf8mb4_unicode_ci)/\1\3/'
}

compare_data() {
    check_schema local_val
    check_schema rds_val

    local args=(
        --default-character-set=utf8mb4
        --single-transaction
        --skip-lock-tables
        --set-gtid-purged=OFF
        --no-tablespaces
        --skip-comments
        --skip-dump-date
        --compact
        --skip-triggers
        --order-by-primary
        --skip-extended-insert
        --hex-blob
    )

    # --------------------------------------------------
    # 1. Compare actual business row data
    # --------------------------------------------------
    echo 'Comparing business row data...'

    local_dump "${args[@]}" \
      --no-create-info soldining \
      > "$WORK/ec2-data.sql"

    rds_dump "${args[@]}" \
      --no-create-info soldining \
      > "$WORK/rds-data.sql"

    if ! cmp -s "$WORK/ec2-data.sql" "$WORK/rds-data.sql"; then
        fail 'Business row data differs; do not cut over.'
    fi

    echo 'Business row data matches.'

    # --------------------------------------------------
    # 2. Compare actual column metadata
    # --------------------------------------------------
    echo 'Comparing column metadata...'

    local column_sql="
        SELECT
            TABLE_NAME,
            ORDINAL_POSITION,
            COLUMN_NAME,
            COLUMN_TYPE,
            IS_NULLABLE,
            COLUMN_DEFAULT,
            CHARACTER_SET_NAME,
            COLLATION_NAME,
            EXTRA,
            HEX(COLUMN_COMMENT)
        FROM INFORMATION_SCHEMA.COLUMNS
        WHERE TABLE_SCHEMA = 'soldining'
        ORDER BY TABLE_NAME, ORDINAL_POSITION;
    "

    local_mysql --default-character-set=utf8mb4 \
      -N -B -e "$column_sql" \
      > "$WORK/ec2-columns.tsv"

    rds_mysql --default-character-set=utf8mb4 \
      -N -B -e "$column_sql" \
      > "$WORK/rds-columns.tsv"

    if ! cmp -s "$WORK/ec2-columns.tsv" "$WORK/rds-columns.tsv"; then
        echo '===== COLUMN METADATA DIFFERENCE ====='

        diff -u \
          "$WORK/ec2-columns.tsv" \
          "$WORK/rds-columns.tsv" || true

        fail 'Business column metadata differs.'
    fi

    echo 'Column metadata matches.'

    # --------------------------------------------------
    # 3. Compare normalized table definitions
    # --------------------------------------------------
    echo 'Comparing normalized table definitions...'

    local_dump "${args[@]}" \
      --no-data soldining |
      normalize_schema > "$WORK/ec2-schema.sql"

    rds_dump "${args[@]}" \
      --no-data soldining |
      normalize_schema > "$WORK/rds-schema.sql"

    if ! cmp -s "$WORK/ec2-schema.sql" "$WORK/rds-schema.sql"; then
        echo '===== SCHEMA DIFFERENCE ====='

        diff -u \
          "$WORK/ec2-schema.sql" \
          "$WORK/rds-schema.sql" || true

        fail 'Business table definitions differ.'
    fi

    echo 'Normalized table definitions match.'

    echo 'All four business tables: deterministic row dumps and table definitions match.'
}
reverse_guard() {
    [[ -s "$MARKER" ]] || fail 'Missing seed checkpoint.'
    [[ "$(rds_val 'SELECT @@read_only;')" == 1 ]] || fail 'RDS is not read-only.'
    local s
    s=$(rds_mysql -e 'SHOW REPLICA STATUS\G')
    single_channel "$s"
    [[ $(field "$s" Source_SSL_Allowed) == Yes && $(field "$s" Source_Port) == 3306 &&
       $(field "$s" Source_Host) == "$REPLICA_IP" && $(field "$s" Source_User) == soldining_reverse_repl && $(field "$s" Replicate_Wild_Do_Table) == 'soldining.%' ]] || fail 'Reverse channel or filter mismatch.'
}
verify_forward_login() {
    PW=$(sm get-secret-value --secret-id "$FORWARD_SECRET" --query SecretString --output text |
      python3 -c 'import json,sys,re; s=json.load(sys.stdin); assert s["username"]=="soldining_repl" and re.fullmatch(r"[0-9a-f]{28}Aa1!",s["password"]); print(s["password"])')
    # Verify the original forward account and its password without rotating it.
    printf '[client]\nuser=soldining_repl\npassword="%s"\n' "$PW" > "$WORK/repl.cnf"
    docker cp "$WORK/repl.cnf" "$CONTAINER:$CTMP/repl.cnf"
    docker exec "$CONTAINER" chmod 600 "$CTMP/repl.cnf"
    docker exec "$CONTAINER" mysql --defaults-extra-file="$CTMP/repl.cnf" --host="$RDS_HOST" --port=3306 --ssl-mode=VERIFY_IDENTITY --ssl-ca="$CA" --connect-timeout=10 -e 'SELECT CURRENT_USER();' >/dev/null
    # The replication thread runs as mysql, not the root client.
    docker exec --user mysql "$CONTAINER" sh -c 'test -r "$1"' check-ca "$CA" || fail 'MySQL cannot read the RDS CA bundle.'
}
verify_rds_app() {
    local sql='SELECT COUNT(*) FROM restaurants;'
    if [[ "${1:-}" != read-only ]]; then
        sql+=' START TRANSACTION; UPDATE reservations SET status=status WHERE 1=0; ROLLBACK;'
    fi
    sm get-secret-value --secret-id "$RDS_APP_SECRET_ARN" --query SecretString --output text |
      python3 -c 'import json,sys; s=json.load(sys.stdin); assert s["username"]=="soldining_app" and s["host"]==sys.argv[1] and s["dbname"]=="soldining" and int(s["port"])==3306; print("[client]\nuser=soldining_app\npassword="+json.dumps(s["password"]))' "$RDS_HOST" > "$WORK/app.cnf"
    docker cp "$WORK/app.cnf" "$CONTAINER:$CTMP/app.cnf"
    docker exec "$CONTAINER" chmod 600 "$CTMP/app.cnf"
    docker exec "$CONTAINER" mysql --defaults-extra-file="$CTMP/app.cnf" --host="$RDS_HOST" --port=3306 --ssl-mode=VERIFY_IDENTITY --ssl-ca="$CA" --connect-timeout=10 --database=soldining -e "$sql" >/dev/null
    echo 'RDS application Secret, TLS and SQL authorization verified.'
}
# The old RDS is reviewed independently of the moving EC2 writer. Preserve
# table definitions, AUTO_INCREMENT, row values and database defaults in the hash.
review_dump() {
    rds_dump --default-character-set=utf8mb4 --single-transaction --skip-lock-tables \
        --set-gtid-purged=OFF --no-tablespaces --skip-triggers --skip-dump-date \
        --order-by-primary --skip-extended-insert --hex-blob --databases soldining
}
review_digest() {
    # Stream the dump. Never put business rows in SSM output or shell variables.
    review_dump | python3 -c '
import hashlib, sys
digest = hashlib.sha256()
last, tables = b"", 0
for line in sys.stdin.buffer:
    digest.update(line)
    tables += line.startswith(b"CREATE TABLE `")
    last = line.rstrip()
if tables != 4 or last != b"-- Dump completed":
    sys.exit("Incomplete review dump.")
print(digest.hexdigest())'
}

# A change of file/offset alone is inconclusive. From the reviewed offset
# through the exact new EOF, allow only rotations and complete, narrowly
# identified RDS heartbeat transactions. The soldining digest is still required.
verify_log_interval() {
    local src=$1 start=$2 dst=$3 end=$4 prefix suffix number last next_file next_num from
    [[ "$src" =~ ^([a-zA-Z0-9._-]+)[.]([0-9]{6,10})$ ]] || fail 'Invalid reviewed binlog file.'
    prefix=${BASH_REMATCH[1]} suffix=${BASH_REMATCH[2]}
    [[ "$start" =~ ^[1-9][0-9]{0,9}$ && "$end" =~ ^[1-9][0-9]{0,9}$ &&
       "$start" -ge 4 && "$end" -ge 4 ]] || fail 'Invalid review positions.'
    if [[ "$src:$start" == "$dst:$end" ]]; then return 0; fi
    [[ "${dst%.*}" == "$prefix" && "${dst##*.}" =~ ^[0-9]{6,10}$ ]] ||
        fail 'Unexpected RDS binlog series. Review again.'
    number=$((10#$suffix))
    last=$((10#${dst##*.}))
    (( last - number <= 32 && (last > number || (last == number && end > start)) )) ||
        fail 'Invalid or excessive binlog interval. Review again.'
    from=$start
    while :; do
        next_file=''
        if (( number < last )); then
            printf -v next_num '%0*d' "${#suffix}" "$((number+1))"
            next_file="$prefix.$next_num"
        else
            [[ "$src" == "$dst" ]] || fail 'Unexpected binlog sequence.'
        fi
        # Batch output escapes tabs/newlines in Info. Do not print SQL/payloads.
        # Read one sentinel beyond the bound. A truncated interval cannot pass.
        if ! rds_mysql --quick -N -B -e "SHOW BINLOG EVENTS IN '$src' FROM $from LIMIT 129;" |
          awk -F '\t' -v file="$src" -v pos="$from" -v target="$next_file" -v last="$end" '
            function heartbeat(query, stamp) {
                stamp=query
                sub(/^use `mysql`; INSERT INTO mysql[.]rds_heartbeat2[(]id, value[)] values [(]1,/, "", stamp)
                sub(/[)].*$/, "", stamp)
                return length(stamp)==13 && stamp ~ /^[0-9]+$/ &&
                    query == ("use `mysql`; INSERT INTO mysql.rds_heartbeat2(id, value) values (1," stamp ") ON DUPLICATE KEY UPDATE value = " stamp)
            }
            BEGIN { header = (pos == 4) ? 2 : 0 }
            NR>128 || rotated || NF!=6 || $1!=file || $2!~/^[0-9]+$/ || $2!=pos ||
                $5!~/^[0-9]+$/ || $5+0<=pos+0 { bad=1; exit }
            {
                ok=0
                if (NR == 1 && header) ok=($3 == "Format_desc")
                else if (NR == 2 && header) ok=($3 == "Previous_gtids")
                else if (!step && $3=="Rotate") {
                    rotated=ok=(target!="" && $6==target ";pos=4")
                } else if (!step && $3=="Anonymous_Gtid") {
                    ok=($4~/^[1-9][0-9]*$/ && $6=="SET @@SESSION.GTID_NEXT= \047ANONYMOUS\047")
                    sid=$4; step=1
                } else if (step && $4==sid) {
                    if (step==1) ok=($3=="Query" && $6=="BEGIN")
                    if (step==2) ok=($3=="Query" && heartbeat($6))
                    if (step==3) ok=($3=="Xid" && $6~/^COMMIT \/\* xid=[0-9]+ \*\/$/)
                    step=(step+1)%4
                }
                if (!ok) {
                    if ($3 ~ /^[A-Za-z0-9_]+$/ && $2 ~ /^[0-9]+$/)
                        print "Unexpected binlog event at " file ":" $2, $3 > "/dev/stderr"
                    bad=1; exit
                }
                pos=$5
            }
            END {exit (bad || step || !NR || NR<header || (target!="" ? !rotated : pos!=last))}'; then
            fail "Unverified binlog interval from $src:$from. Inspect RDS writes or missing logs before a new review."
        fi
        [[ -n "$next_file" ]] || break
        src=$next_file from=4
        number=$((number+1))
    done
    echo 'Verified binlog interval: only rotations or complete RDS heartbeats.'
}

# Keep these local: seed uses LOG_FILE/LOG_POS for the EC2 source.
check_review_evidence() {
    local review_id uuid file pos digest proof extra LOG_FILE LOG_POS current
    [[ "$APPROVED_RUN_ID" =~ ^[0-9]+-[0-9]+$ && -s "$REVIEW_MARKER" ]] ||
        fail 'Missing review ID or evidence.'
    read -r review_id uuid file pos digest proof extra < "$REVIEW_MARKER"
    [[ "$review_id" == "$APPROVED_RUN_ID" && "$uuid" == "$RDS_UUID" && -z "$extra" ]] ||
        fail 'Review ID or old RDS identity changed.'
    [[ "$digest" =~ ^[0-9a-f]{64}$ && $(wc -l < "$REVIEW_MARKER") == 1 ]] ||
        fail 'Legacy or invalid review. Run a new review to capture the soldining digest.'
    [[ "$proof" =~ ^[0-9a-f]{64}$ && "$proof" == "$SNAPSHOT_PROOF" ]] ||
        fail 'Missing or changed review snapshot. Inspect and run a new review.'
    check_schema rds_val
    current=$(review_digest) || fail 'Cannot fingerprint old RDS.'
    [[ "$current" == "$digest" ]] || fail 'Old RDS rows or schema changed. Reconcile and review again.'
    read_coord rds_val
    echo "Review $review_id: $file:$pos -> $LOG_FILE:$LOG_POS"
    verify_log_interval "$file" "$pos" "$LOG_FILE" "$LOG_POS"
    file=$LOG_FILE pos=$LOG_POS
    read_coord rds_val
    [[ "$file" == "$LOG_FILE" && "$pos" == "$LOG_POS" && "$(rds_val 'SELECT @@server_uuid;')" == "$uuid" ]] ||
        fail 'RDS changed while checking review evidence. Inspect and review again.'
    echo 'RDS review evidence verified.'
}
check_seed_run_id() {
    [[ "$APPROVED_RUN_ID" =~ ^[0-9]+-[0-9]+$ && -s "$MARKER" &&
       "$(cat "$MARKER")" == "$APPROVED_RUN_ID" ]] || fail 'Seed run ID does not match the current seed.'
}
case "$MODE" in
confirm-ro)
    wait_ro 1
    echo 'RDS read_only=1 confirmed by SQL.'
    ;;
snapshot-check)
    new_cycle_guard
    wait_ro 1; no_channel rds_mysql
    check_schema local_val; check_schema rds_val
    before=$(review_digest) || fail 'Cannot fingerprint soldining before snapshot.'
    wait_ro 1; no_channel rds_mysql
    # Preserve the previous coordinates for diagnosis, but never allow them
    # to authorize a restore once another snapshot has been requested.
    if [[ -e "$REVIEW_MARKER" || -e "$PENDING_REVIEW" ]]; then
        install -d -m 700 "$BASE/failback-reviews"
        archive="$BASE/failback-reviews/before-$RUN_ID"
        mkdir -m 700 "$archive"
        for previous in "$REVIEW_MARKER" "$PENDING_REVIEW"; do
            if [[ -e "$previous" ]]; then mv "$previous" "$archive/"; fi
        done
    fi
    printf '%s %s %s\n' "$RUN_ID" "$RDS_UUID" "$before" > "$PENDING_REVIEW.new"
    mv "$PENDING_REVIEW.new" "$PENDING_REVIEW"
    echo 'RDS fenced and soldining fingerprint recorded before snapshot.'
    ;;
review)
    new_cycle_guard
    [[ -s "$PENDING_REVIEW" && ! -e "$REVIEW_MARKER" && "$SNAPSHOT_PROOF" =~ ^[0-9a-f]{64}$ ]] ||
        fail 'Missing pre-snapshot evidence or verified snapshot.'
    read -r pending_id pending_uuid before extra < "$PENDING_REVIEW"
    [[ "$pending_id" == "$RUN_ID" && "$pending_uuid" == "$RDS_UUID" &&
       "$before" =~ ^[0-9a-f]{64}$ && -z "$extra" ]] || fail 'Snapshot run or RDS UUID changed.'
    wait_ro 1
    no_channel rds_mysql
    check_schema local_val; check_schema rds_val
    read_coord rds_val
    REVIEW_START_FILE=$LOG_FILE REVIEW_START_POS=$LOG_POS
    echo 'Old RDS is isolated; review RDS-only transactions before replacing data.'
    for fn in local_mysql rds_mysql; do
        echo "===== $fn ====="
        "$fn" -e "SELECT 'restaurants' AS business_table, COUNT(*) AS row_count FROM soldining.restaurants UNION ALL SELECT 'menus', COUNT(*) FROM soldining.menus UNION ALL SELECT 'restaurant_requests', COUNT(*) FROM soldining.restaurant_requests UNION ALL SELECT 'reservations', COUNT(*) FROM soldining.reservations; SHOW BINARY LOG STATUS;"
    done
    if [[ -s "$BASE/pre-promotion-status.txt" ]]; then
        grep -E '^[[:space:]]*(Relay_Source_Log_File|Exec_Source_Log_Pos):' "$BASE/pre-promotion-status.txt" || true
    fi
    REVIEW_DIGEST=$(review_digest) || fail 'Unable to capture complete RDS review digest.'
    [[ "$REVIEW_DIGEST" == "$before" ]] || fail 'Old RDS soldining changed during snapshot. Reconcile before a new review.'
    echo 'Pre/post snapshot soldining digests match. Recording post-snapshot coordinates.'
    wait_ro 1; no_channel rds_mysql
    read_coord rds_val
    verify_log_interval "$REVIEW_START_FILE" "$REVIEW_START_POS" "$LOG_FILE" "$LOG_POS"
    printf '%s %s %s %s %s %s\n' "$RUN_ID" "$RDS_UUID" "$LOG_FILE" "$LOG_POS" "$REVIEW_DIGEST" "$SNAPSHOT_PROOF" > "$REVIEW_MARKER.new"
    mv "$REVIEW_MARKER.new" "$REVIEW_MARKER"
    rm -f "$PENDING_REVIEW"
    echo "Review ID: $RUN_ID (RDS fingerprint recorded. Reconcile RDS-only data separately.)"
    ;;
review-check)
    new_cycle_guard; wait_ro 1
    no_channel rds_mysql
    check_review_evidence
    echo 'Old RDS review evidence is current.'
    ;;
backup)
    new_cycle_guard; wait_ro 1; no_channel rds_mysql
    check_schema local_val
    check_review_evidence
    RUN_DIR="$BASE/failback-runs/$RUN_ID"
    install -d -m 700 "$BASE/failback-runs"
    mkdir -m 700 "$RUN_DIR"
    cp "$REVIEW_MARKER" "$RUN_DIR/review.txt"
    printf '%s\n' "$EC2_UUID" > "$RUN_DIR/ec2-uuid.txt"
    # Keep RDS read-only through both dumps. EC2 remains the application writer.
    local_dump --default-character-set=utf8mb4 --single-transaction --source-data=2 \
        --set-gtid-purged=OFF --no-tablespaces --skip-lock-tables --databases soldining > "$RUN_DIR/ec2-baseline.sql"
    grep -q '^-- Dump completed on' "$RUN_DIR/ec2-baseline.sql" || fail 'Incomplete EC2 dump.'
    coord=$(python3 -c '
import re,sys
pattern = re.compile(rb"^-- CHANGE REPLICATION SOURCE TO SOURCE_LOG_FILE=\x27([a-zA-Z0-9._-]+)\x27, SOURCE_LOG_POS=(\d+);")
with open(sys.argv[1],"rb") as dump:
    hits = [m.groups() for line in dump if (m := pattern.match(line))]
if len(hits) != 1:
    sys.exit("Missing or ambiguous EC2 baseline position.")
print(*(s.decode("ascii") for s in hits[0]))' "$RUN_DIR/ec2-baseline.sql")
    printf '%s\n' "$coord" > "$RUN_DIR/baseline-position.txt"
    echo "Baseline position: $coord"
    review_dump > "$RUN_DIR/rds-before-restore.sql"
    [[ "$(sha256sum "$RUN_DIR/rds-before-restore.sql" | cut -d' ' -f1)" == "$(awk '{print $5}' "$REVIEW_MARKER")" ]] ||
        fail 'Backup no longer matches the reviewed RDS. Reconcile and review again.'
    (cd "$RUN_DIR" && sha256sum ec2-baseline.sql baseline-position.txt rds-before-restore.sql review.txt ec2-uuid.txt > SHA256SUMS)
    wait_ro 1
    echo 'Backups staged. Old RDS remains read-only.'
    ;;
seed)
    new_cycle_guard; wait_ro 0; no_channel rds_mysql
    check_schema local_val
    RUN_DIR="$BASE/failback-runs/$RUN_ID"
    (cd "$RUN_DIR" && sha256sum -c --strict SHA256SUMS) || fail 'Backup checksum verification failed.'
    cmp -s "$REVIEW_MARKER" "$RUN_DIR/review.txt" && [[ "$(cat "$RUN_DIR/ec2-uuid.txt")" == "$EC2_UUID" ]] ||
        fail 'Review or EC2 source changed after backup.'
    read -r LOG_FILE LOG_POS < "$RUN_DIR/baseline-position.txt"
    verify_source_position "$LOG_FILE" "$LOG_POS"
    # A new 32-byte password per cycle. The exact same value goes to EC2 and RDS.
    PW="$(openssl rand -hex 14)Aa1!"
    printf '{"username":"soldining_reverse_repl","password":"%s"}\n' "$PW" > "$WORK/reverse.json"
    sm put-secret-value --secret-id "$REVERSE_SECRET" --secret-string "file://$WORK/reverse.json" >/dev/null
    if ! local_mysql >/dev/null 2>"$WORK/sql-error" <<SQL
SET SESSION sql_log_bin=0;
USE mysql;
CREATE USER IF NOT EXISTS 'soldining_reverse_repl'@'%' IDENTIFIED BY '$PW' REQUIRE SSL;
ALTER USER 'soldining_reverse_repl'@'%' IDENTIFIED BY '$PW' REQUIRE SSL;
GRANT REPLICATION SLAVE, REPLICATION CLIENT ON *.* TO 'soldining_reverse_repl'@'%';
SQL
    then fail 'Reverse replication account setup failed (secret-bearing SQL output suppressed).'; fi
    # Only the isolated RDS business DB is replaced; EC2 and MySQL system schemas are untouched.
    new_cycle_guard; no_channel rds_mysql
    [[ "$(rds_val 'SELECT @@read_only,@@super_read_only;')" == $'0\t0' ]] || fail 'RDS not writable for seed.'
    check_review_evidence
    # From here a partial restore is possible. Never automatically reseed.
    printf '%s\n' "$RUN_ID" > "$MARKER"
    rds_mysql -e 'DROP DATABASE soldining;'
    rds_mysql --default-character-set=utf8mb4 < "$RUN_DIR/ec2-baseline.sql"
    check_schema rds_val
    if ! rds_mysql >/dev/null 2>"$WORK/sql-error" <<SQL
CALL mysql.rds_set_external_source('$REPLICA_IP',3306,'soldining_reverse_repl','$PW','$LOG_FILE',$LOG_POS,1);
SQL
    then fail 'RDS external source setup failed (secret-bearing SQL output suppressed).'; fi
    unset PW
    touch "$RUN_DIR/source-configured"
    echo 'RDS baseline and external source configured. Replication not yet started.'
    ;;
reverse-start)
    primary_guard; wait_ro 1; reverse_guard
    [[ "$(cat "$MARKER")" == "$RUN_ID" && ! -e "$READY" ]] || fail 'Unexpected seed run.'
    s=$(rds_mysql -e 'SHOW REPLICA STATUS\G')
    [[ ! -e "$FENCED" ]] ||
        fail 'Cutover already started.'
    SEED_DIR="$BASE/failback-runs/$RUN_ID"
    test -s "$SEED_DIR/baseline-position.txt" ||
        fail 'Missing baseline position.'
    grep -q '^-- Dump completed on' \
        "$SEED_DIR/ec2-baseline.sql" ||
        fail 'Incomplete EC2 dump.'
    grep -Eq '^-- Dump completed( on .*)?$' \
        "$SEED_DIR/rds-before-restore.sql" ||
        fail 'Incomplete RDS backup.'
    read -r BASE_FILE BASE_POS \
        < "$SEED_DIR/baseline-position.txt"
    verify_source_position "$BASE_FILE" "$BASE_POS"
    if [[ -f "$SEED_DIR/SHA256SUMS" ]]; then
        [[ -f "$SEED_DIR/source-configured" && "$(cat "$SEED_DIR/ec2-uuid.txt")" == "$EC2_UUID" ]] ||
            fail 'Source configuration incomplete or EC2 identity changed.'
    fi
    if [[ $(field "$s" Replica_IO_Running) == No && $(field "$s" Replica_SQL_Running) == No ]]; then
        [[ $(field "$s" Source_Log_File) == "$BASE_FILE" &&
           $(field "$s" Read_Source_Log_Pos) == "$BASE_POS" &&
           $(field "$s" Relay_Source_Log_File) == "$BASE_FILE" &&
           $(field "$s" Exec_Source_Log_Pos) == "$BASE_POS" &&
           $(field "$s" Last_IO_Errno) == 0 && $(field "$s" Last_SQL_Errno) == 0 ]] ||
            fail 'Seed coordinate mismatch or channel error.'
        echo "Seed checkpoint verified: $BASE_FILE $BASE_POS"
        touch "$SEED_DIR/start-requested"
        rds_mysql -e 'CALL mysql.rds_start_replication;'
    else
        [[ -e "$SEED_DIR/start-requested" ]] || fail 'Unexpected running reverse channel.'
        echo 'Start already requested. Rechecking reverse CDC without resetting the channel.'
    fi
    wait_healthy rds_mysql "$REPLICA_IP" "$EC2_UUID" soldining_reverse_repl
    read_coord local_val; wait_pos rds_val "$LOG_FILE" "$LOG_POS"
    wait_healthy rds_mysql "$REPLICA_IP" "$EC2_UUID" soldining_reverse_repl
    touch "$READY"
    echo 'Reverse CDC ready (TLS encryption, RDS external-source server certificate verification not enabled).'
    ;;
cutover-check)
    primary_guard; reverse_guard
    check_seed_run_id
    [[ -e "$READY" && ! -e "$FENCED" ]] || fail 'Reverse prepare incomplete or cutover already started.'
    wait_healthy rds_mysql "$REPLICA_IP" "$EC2_UUID" soldining_reverse_repl
    # Test both credentials and the server-side CA file before fencing the writer.
    verify_forward_login
    unset PW
    verify_rds_app read-only
    read_coord local_val; wait_pos rds_val "$LOG_FILE" "$LOG_POS"
    echo 'Cutover preflight OK.'
    ;;
fence-and-drain)
    primary_guard; reverse_guard
    check_seed_run_id
    [[ -e "$READY" && ! -e "$FENCED" ]] || fail 'Invalid cutover stage.'
    local_mysql -e 'SET PERSIST read_only=ON; SET PERSIST super_read_only=ON;'
    [[ "$(local_val 'SELECT @@read_only,@@super_read_only;')" == $'1\t1' ]] || fail 'EC2 write fence not confirmed.'
    for _ in {1..30}; do
        pending=$(local_val 'SELECT COUNT(*) FROM information_schema.innodb_trx;')
        [[ "$pending" == 0 ]] && break
        sleep 1
    done
    [[ "$pending" == 0 ]] || fail 'EC2 transactions remain.'
    read_coord local_val
    FINAL_FILE=$LOG_FILE FINAL_POS=$LOG_POS
    echo "EC2 final position: $FINAL_FILE $FINAL_POS"
    wait_healthy rds_mysql "$REPLICA_IP" "$EC2_UUID" soldining_reverse_repl
    wait_pos rds_val "$FINAL_FILE" "$FINAL_POS"
    s=$(rds_mysql -e 'SHOW REPLICA STATUS\G')
    [[ $(field "$s" Relay_Source_Log_File) == "$FINAL_FILE" && $(field "$s" Exec_Source_Log_Pos) == "$FINAL_POS" && $(field "$s" Last_SQL_Errno) == 0 ]] || fail 'Final reverse checkpoint mismatch.'
    compare_data
    read_coord local_val
    [[ "$LOG_FILE" == "$FINAL_FILE" && "$LOG_POS" == "$FINAL_POS" ]] || fail 'EC2 binlog moved during comparison.'
    rds_mysql -e 'CALL mysql.rds_stop_replication;'
    s=$(rds_mysql -e 'SHOW REPLICA STATUS\G')
    [[ $(field "$s" Replica_IO_Running) == No && $(field "$s" Replica_SQL_Running) == No && $(field "$s" Relay_Source_Log_File) == "$FINAL_FILE" && $(field "$s" Exec_Source_Log_Pos) == "$FINAL_POS" ]] || fail 'Reverse stop/checkpoint not confirmed.'
    rds_mysql -e 'CALL mysql.rds_reset_external_source;'
    no_channel rds_mysql
    printf '%s %s\n' "$FINAL_FILE" "$FINAL_POS" > "$FENCED"
    echo 'EC2 fenced; reverse CDC drained, compared and removed.'
    ;;
forward-start)
    check_seed_run_id
    [[ -s "$FENCED" && "$(local_val 'SELECT @@read_only,@@super_read_only;')" == $'1\t1' ]] || fail 'EC2 is not fenced.'
    no_channel local_mysql; no_channel rds_mysql
    wait_ro 0
    [[ "$(rds_val 'SELECT @@read_only,@@super_read_only;')" == $'0\t0' ]] || fail 'RDS is not writable.'
    compare_data
    verify_forward_login
    verify_rds_app
    rds_mysql -e "CALL mysql.rds_set_configuration('binlog retention hours',48);"
    read_coord rds_val
    echo "Forward start position: $LOG_FILE $LOG_POS"
    if ! local_mysql >/dev/null 2>"$WORK/sql-error" <<SQL
CHANGE REPLICATION SOURCE TO SOURCE_HOST='$RDS_HOST', SOURCE_PORT=3306,
SOURCE_USER='soldining_repl', SOURCE_PASSWORD='$PW', SOURCE_LOG_FILE='$LOG_FILE', SOURCE_LOG_POS=$LOG_POS,
SOURCE_AUTO_POSITION=0, SOURCE_SSL=1, SOURCE_SSL_CA='$CA', SOURCE_SSL_VERIFY_SERVER_CERT=1,
SOURCE_CONNECT_RETRY=10, SOURCE_RETRY_COUNT=0;
START REPLICA;
SQL
    then fail 'Forward source configuration failed (secret-bearing SQL output suppressed).'; fi
    unset PW
    wait_healthy local_mysql "$RDS_HOST" "$RDS_UUID" soldining_repl
    wait_pos local_val "$LOG_FILE" "$LOG_POS"
    echo 'Forward CDC established while application remains fenced.'
    ;;
finalize)
    check_seed_run_id
    [[ -s "$FENCED" && -s "$MARKER" && -e "$READY" ]] || fail 'Missing cutover evidence.'
    [[ "$(local_val 'SELECT @@read_only,@@super_read_only;')" == $'1\t1' && "$(rds_val 'SELECT @@read_only,@@super_read_only;')" == $'0\t0' ]] || fail 'Unexpected database roles.'
    no_channel rds_mysql
    wait_healthy local_mysql "$RDS_HOST" "$RDS_UUID" soldining_repl
    read_coord rds_val; wait_pos local_val "$LOG_FILE" "$LOG_POS"
    compare_data
    verify_rds_app
    # Match the existing init-replication/promote-replica marker format.
    printf '%s\n' "$RDS_UUID" > "$BASE/replication-complete.new"
    mv "$BASE/replication-complete.new" "$BASE/replication-complete"
    ARCHIVE="$BASE/failback-runs/$(cat "$MARKER")/markers-$RUN_ID"
    install -d -m 700 "$ARCHIVE"
    for f in promotion-started primary-promoted pre-promotion-status.txt promotion-binlog-position.txt failback-prepare-started failback-reverse-ready failback-fenced failback-review-ready; do
        if [[ -e "$BASE/$f" ]]; then mv "$BASE/$f" "$ARCHIVE/"; fi
    done
    echo 'Forward CDC and data validated; promotion markers archived.'
    ;;
*) fail 'Unknown remote operation.' ;;
esac
