#!/bin/bash
# 역할 : 초기 데이터 적재 및 Replication
# 실행위치 : EC2 MySQL

set -euo pipefail
umask 077

#------------------------------------------------------------------------------
# 1. 기본 변수 및 필수 환경변수 확인
#------------------------------------------------------------------------------

: "${AWS_REGION:?AWS_REGION is required}"
: "${RDS_HOST:?RDS_HOST is required}"
: "${RDS_PORT:?RDS_PORT is required}"
: "${RDS_SECRET_ARN:?RDS_SECRET_ARN is required}"
: "${REPL_SECRET_ARN:?REPL_SECRET_ARN is required}"
: "${REPLICA_IP:?REPLICA_IP is required}"
: "${DB_NAME:?DB_NAME is required}"
: "${APP_SECRET_ARN:?APP_SECRET_ARN is required}"

CONTAINER="sol-mysql-replica"
BOOTSTRAP="/opt/sol-mysql/bootstrap-complete"
MARKER="/opt/sol-mysql/replication-complete"

RDS_CA="/etc/sol-tls/rds-global-bundle.pem"
LOCAL_CNF="/run/secrets/mysql-client.cnf"

[[ "$DB_NAME" == "soldining" ]]
[[ "$RDS_PORT" == "3306" ]]
[[ "$RDS_HOST" =~ ^[a-zA-Z0-9.-]+$ ]]

python3 -c '
import ipaddress, sys
ipaddress.IPv4Address(sys.argv[1])
' "$REPLICA_IP"

fail() {
    echo "ERROR: $*" >&2
    exit 1
}

echo "========================================"
echo "Soldining MySQL Replication"
echo "========================================"

#------------------------------------------------------------------------------
# 2. MySQL 초기 설치 완료 대기
#------------------------------------------------------------------------------

echo "Waiting for MySQL bootstrap..."

READY=false

for _ in {1..120}; do

    if [ -f "$BOOTSTRAP" ] &&
       docker exec "$CONTAINER" mysql \
           --defaults-extra-file="$LOCAL_CNF" \
           -N -e "SELECT 1;" >/dev/null 2>&1; then

        READY=true
        break

    fi

    sleep 5

done

[ "$READY" = "true" ] ||
    fail "MySQL bootstrap did not complete."

echo "MySQL bootstrap completed."

# 중복 초기화 방지
exec 9>/opt/sol-mysql/replication.lock
flock -n 9 || fail "Another replication initialization is running."

[ ! -e /opt/sol-mysql/promotion-started ] ||
    fail "Promotion has started. Replication initialization refused."

#------------------------------------------------------------------------------
# 3. 임시 작업환경 및 MySQL 접속 함수
#------------------------------------------------------------------------------

WORK_DIR=$(mktemp -d)
CONTAINER_TMP=""
WRITABLE=0

replica_mysql() {
    docker exec -i "$CONTAINER" mysql \
        --defaults-extra-file="$LOCAL_CNF" \
        "$@"
}

cleanup() {

    RC=$?
    trap - EXIT
    set +e

    # Import 실패 시에도 Read Only 복구
    if [ "$WRITABLE" = "1" ]; then

        replica_mysql -e "
            SET GLOBAL read_only=ON;
            SET GLOBAL super_read_only=ON;
        " >/dev/null 2>&1 || {
            echo "ERROR: Read Only restoration failed." >&2
            RC=1
        }

    fi

    if [ -n "$CONTAINER_TMP" ]; then
        docker exec "$CONTAINER" \
            rm -rf "$CONTAINER_TMP" >/dev/null 2>&1
    fi

    rm -rf "$WORK_DIR"

    exit "$RC"
}

trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

CONTAINER_TMP=$(docker exec "$CONTAINER" \
    mktemp -d /tmp/sol-repl.XXXXXX)

sm() {
    aws secretsmanager "$@" \
        --region "$AWS_REGION" \
        --no-cli-pager
}

#------------------------------------------------------------------------------
# 4. RDS 관리자 Secret 조회
#------------------------------------------------------------------------------

echo "Retrieving RDS credentials..."

sm get-secret-value \
    --secret-id "$RDS_SECRET_ARN" \
    --query SecretString \
    --output text |
python3 -c '
import json, sys

secret = json.load(sys.stdin)

print("[client]")
print("user=" + json.dumps(secret["username"], ensure_ascii=False))
print("password=" + json.dumps(secret["password"], ensure_ascii=False))
' > "$WORK_DIR/rds.cnf"

chmod 600 "$WORK_DIR/rds.cnf"

docker cp \
    "$WORK_DIR/rds.cnf" \
    "$CONTAINER:$CONTAINER_TMP/rds.cnf"

docker exec "$CONTAINER" \
    chmod 600 "$CONTAINER_TMP/rds.cnf"

rds_mysql() {
    docker exec -i "$CONTAINER" mysql \
        --defaults-extra-file="$CONTAINER_TMP/rds.cnf" \
        --host="$RDS_HOST" \
        --port="$RDS_PORT" \
        --ssl-mode=VERIFY_IDENTITY \
        --ssl-ca="$RDS_CA" \
        --connect-timeout=10 \
        "$@"
}

#------------------------------------------------------------------------------
# 5. RDS 및 Replica 설정 검증
#------------------------------------------------------------------------------

echo "Checking RDS connectivity and configuration..."

rds_mysql -e "
    SELECT
        @@version,
        @@server_id,
        @@log_bin,
        @@binlog_format,
        @@gtid_mode,
        @@read_only;
"

replica_mysql -e "
    SELECT
        @@version,
        @@server_id,
        @@log_bin,
        @@binlog_format,
        @@gtid_mode,
        @@read_only,
        @@super_read_only,
        @@require_secure_transport;
"

SOURCE_UUID=$(rds_mysql -N -e "SELECT @@server_uuid;")
SOURCE_ID=$(rds_mysql -N -e "SELECT @@server_id;")
REPLICA_ID=$(replica_mysql -N -e "SELECT @@server_id;")

SOURCE_VERSION=$(rds_mysql -N -e "SELECT VERSION();")
REPLICA_VERSION=$(replica_mysql -N -e "SELECT VERSION();")

python3 - "$SOURCE_VERSION" "$REPLICA_VERSION" <<'PY'
import re, sys

def version(value):
    match = re.match(r"(\d+)\.(\d+)\.(\d+)", value)
    if not match:
        raise SystemExit("Invalid MySQL version")
    return tuple(map(int, match.groups()))

source = version(sys.argv[1])
replica = version(sys.argv[2])

if source[:2] != (8, 4) or replica[:2] != (8, 4):
    raise SystemExit("Expected MySQL 8.4 on both servers")

if replica != source:
    raise SystemExit(f"Failback requires matching patches. RDS={sys.argv[1]} EC2={sys.argv[2]}. "
                     "Align the versions before initializing CDC. Do not downgrade a live server.")
PY

[ "$SOURCE_ID" != "$REPLICA_ID" ] ||
    fail "Source and replica server_id are identical."

[ "$(rds_mysql -N -e 'SELECT @@log_bin;')" = "1" ] ||
    fail "RDS binary logging is disabled."

[ "$(rds_mysql -N -e 'SELECT @@binlog_format;')" = "ROW" ] ||
    fail "RDS binlog_format must be ROW."

[ "$(rds_mysql -N -e 'SELECT @@read_only;')" = "0" ] ||
    fail "RDS is not writable."

[ "$(replica_mysql -N -e 'SELECT @@gtid_mode;')" = "OFF_PERMISSIVE" ] ||
    fail "Unexpected replica GTID mode."

[ "$(replica_mysql -N -e 'SELECT @@log_bin;')" = "1" ] ||
    fail "Replica binary logging is disabled."

[ "$(replica_mysql -N -e 'SELECT @@require_secure_transport;')" = "1" ] ||
    fail "Replica secure transport is disabled."

[ "$(replica_mysql -N -e 'SELECT @@read_only;')" = "1" ] ||
    fail "Replica is writable. Check for manual failover."

[ "$(replica_mysql -N -e 'SELECT @@super_read_only;')" = "1" ] ||
    fail "Replica super_read_only is disabled."

#------------------------------------------------------------------------------
# 6. 복제 상태 확인 함수
#------------------------------------------------------------------------------

status_value() {
    awk -v key="$1" '
        $1 == key ":" {
            sub(/^[[:space:]]*[^:]+:[[:space:]]*/, "")
            print
            exit
        }
    ' <<< "$STATUS"
}

verify_replication() {

    HEALTHY=false

    for _ in {1..60}; do

        STATUS=$(replica_mysql -e 'SHOW REPLICA STATUS\G')

        IO_RUNNING=$(status_value Replica_IO_Running)
        SQL_RUNNING=$(status_value Replica_SQL_Running)
        SOURCE_HOST=$(status_value Source_Host)
        CURRENT_UUID=$(status_value Source_UUID)
        SOURCE_USER=$(status_value Source_User)

        LAG=$(status_value Seconds_Behind_Source)
        IO_ERRNO=$(status_value Last_IO_Errno)
        SQL_ERRNO=$(status_value Last_SQL_Errno)

        SSL_ALLOWED=$(status_value Source_SSL_Allowed)
        SSL_VERIFY=$(status_value Source_SSL_Verify_Server_Cert)

        FILTER_DB=$(status_value Replicate_Do_DB)
        FILTER_TABLE=$(status_value Replicate_Wild_Do_Table)

        if [[ "$IO_RUNNING" == "Yes" &&
              "$SQL_RUNNING" == "Yes" &&
              "$SOURCE_HOST" == "$RDS_HOST" &&
              "$CURRENT_UUID" == "$SOURCE_UUID" &&
              "$SOURCE_USER" == "soldining_repl" &&
              "$SSL_ALLOWED" == "Yes" &&
              "$SSL_VERIFY" == "Yes" &&
              "$FILTER_DB" == "$DB_NAME" &&
              "$FILTER_TABLE" == "$DB_NAME.%" &&
              "$IO_ERRNO" == "0" &&
              "$SQL_ERRNO" == "0" &&
              "$LAG" =~ ^[0-9]+$ ]] &&
           (( LAG <= 10 )); then

            HEALTHY=true
            break

        fi

        sleep 5

    done

    # 민감정보가 아닌 상태 정보만 출력
    echo "Replica_IO_Running: $IO_RUNNING"
    echo "Replica_SQL_Running: $SQL_RUNNING"
    echo "Seconds_Behind_Source: $LAG"
    echo "Last_IO_Errno: $IO_ERRNO"
    echo "Last_SQL_Errno: $SQL_ERRNO"
    echo "Source_SSL_Allowed: $SSL_ALLOWED"
    echo "Source_SSL_Verify_Server_Cert: $SSL_VERIFY"

    [ "$HEALTHY" = "true" ] ||
        fail "Replication health check failed."

    # RDS의 현재 Binary Log 위치까지 반영됐는지 확인
    CURRENT_LOG=$(rds_mysql -N -e "SHOW BINARY LOG STATUS;")

    IFS=$'\t' read -r LOG_FILE LOG_POS REST <<< "$CURRENT_LOG"

    [[ "$LOG_FILE" =~ ^[a-zA-Z0-9._-]+$ ]] ||
        fail "Invalid binary log file."

    [[ "$LOG_POS" =~ ^[0-9]+$ ]] ||
        fail "Invalid binary log position."

    WAIT_RESULT=$(replica_mysql -N -e "
        SELECT SOURCE_POS_WAIT('$LOG_FILE', $LOG_POS, 120);
    ")

    [[ "$WAIT_RESULT" =~ ^[0-9]+$ ]] ||
        fail "Replica did not catch up to source position."

    [ "$(replica_mysql -N -e 'SELECT @@read_only;')" = "1" ] ||
        fail "Replica read_only is disabled."

    [ "$(replica_mysql -N -e 'SELECT @@super_read_only;')" = "1" ] ||
        fail "Replica super_read_only is disabled."

    echo "Source binary log position verified."

    replica_mysql -e "SHOW TABLES FROM soldining;"

    printf '%s\n' "$SOURCE_UUID" > "$MARKER"

    echo "========================================"
    echo "Replication verification SUCCESS"
    echo "========================================"
}

#------------------------------------------------------------------------------
# 6-1. EC2 MySQL WAS 전용 계정 생성 및 검증
#------------------------------------------------------------------------------

configure_replica_was() {

    echo "Preparing replica WAS account..."

    # EC2 자체 CA 인증서 존재 확인
    [ -s /opt/sol-mysql/tls/ca.pem ] ||
        fail "Replica CA certificate not found."

    # Secret에 현재 EC2 IP와 CA 인증서 저장
    prepare_was_secret \
        "$APP_SECRET_ARN" \
        "$REPLICA_IP" \
        "$RDS_PORT" \
        "/opt/sol-mysql/tls/ca.pem"

    docker cp \
        "$WORK_DIR/was-client.cnf" \
        "$CONTAINER:$CONTAINER_TMP/was-client.cnf"

    docker exec "$CONTAINER" \
        chmod 600 "$CONTAINER_TMP/was-client.cnf"

    # 실제 TCP + TLS 접속 옵션
    local APP_CMD=(
        docker exec "$CONTAINER"
        mysql
        "--defaults-extra-file=$CONTAINER_TMP/was-client.cnf"
        "--host=$REPLICA_IP"
        "--port=$RDS_PORT"
        "--protocol=TCP"
        "--ssl-mode=VERIFY_IDENTITY"
        "--ssl-ca=/etc/sol-tls/ca.pem"
        "--connect-timeout=10"
    )

    local RESET_PASSWORD=1
    local CURRENT_ACCOUNT

    # 기존 계정으로 접속되면 패스워드 변경 생략
    if CURRENT_ACCOUNT=$(
        "${APP_CMD[@]}" -N -B \
            -e "SELECT CURRENT_USER();" 2>/dev/null
    ) && [ "$CURRENT_ACCOUNT" = "soldining_app@%" ]; then

        RESET_PASSWORD=0

    fi

    # Standby 상태가 맞는지 다시 확인
    [ "$(replica_mysql -N -e 'SELECT @@read_only;')" = "1" ] ||
        fail "Replica is writable. Account initialization refused."

    [ "$(replica_mysql -N -e 'SELECT @@super_read_only;')" = "1" ] ||
        fail "Replica super_read_only is disabled."

    # 기존 cleanup 함수에서 실패 시 Read Only를 복구하도록 설정
    WRITABLE=1

    # 관리자 계정 작업을 위해 super_read_only만 해제
    replica_mysql -e "
        SET GLOBAL super_read_only=OFF;
    "

    # 일반 WAS 계정의 쓰기는 계속 차단
    [ "$(replica_mysql -N -e 'SELECT @@read_only;')" = "1" ] ||
        fail "Replica read_only must remain enabled."

    # 계정 관리 작업은 로컬 Binary Log에 남기지 않음
    if ! {
        printf 'SET SESSION sql_log_bin=0;\n'
        was_account_sql "$RESET_PASSWORD"
    } | replica_mysql \
        > /dev/null \
        2>"$WORK_DIR/replica-was-error.log"; then

        fail "Replica WAS account configuration failed."

    fi

    # Read Only 상태 복구
    replica_mysql -e "
        SET GLOBAL read_only=ON;
        SET GLOBAL super_read_only=ON;
    "

    [ "$(replica_mysql -N -e 'SELECT @@read_only;')" = "1" ] ||
        fail "Replica read_only restoration failed."

    [ "$(replica_mysql -N -e 'SELECT @@super_read_only;')" = "1" ] ||
        fail "Replica super_read_only restoration failed."

    WRITABLE=0

    # WAS 계정 실제 로그인 검증
    CURRENT_ACCOUNT=$(
        "${APP_CMD[@]}" -N -B \
            -e "SELECT CURRENT_USER();"
    )

    [ "$CURRENT_ACCOUNT" = "soldining_app@%" ] ||
        fail "Unexpected replica WAS account."

    "${APP_CMD[@]}" -e "
        SELECT CURRENT_USER();

        SELECT COUNT(*) FROM soldining.restaurants;

        SHOW SESSION STATUS LIKE 'Ssl_cipher';

        SHOW GRANTS;
    "

    echo "Replica WAS account verification SUCCESS"

}

#------------------------------------------------------------------------------
# 7. 기존 복제 여부 확인 (중복 초기화 방지)
#------------------------------------------------------------------------------

STATUS=$(replica_mysql -e 'SHOW REPLICA STATUS\G')

if [ -n "$STATUS" ]; then

    echo "Existing replication channel detected."
    echo "Skipping dump, import and credential initialization."

    sm get-secret-value \
        --secret-id "$REPL_SECRET_ARN" \
        --query VersionId \
        --output text >/dev/null

    rds_mysql -e "
        CALL mysql.rds_set_configuration(
            'binlog retention hours', 48
        );
    "

    verify_replication

    configure_replica_was

    exit 0

fi

[ ! -f "$MARKER" ] ||
    fail "Replication marker exists but channel is missing."

# 기존 데이터가 존재하면 자동 덮어쓰기 금지
EXISTING_DB=$(replica_mysql -N -e "
    SELECT COUNT(*)
    FROM information_schema.schemata
    WHERE schema_name='$DB_NAME';
")

[ "$EXISTING_DB" = "0" ] ||
    fail "Replica database already exists. Automatic import refused."

echo "Fresh replica confirmed."

#------------------------------------------------------------------------------
# 8. RDS Binary Log 보존 기간 설정
#------------------------------------------------------------------------------

rds_mysql -e "
    CALL mysql.rds_set_configuration(
        'binlog retention hours', 48
    );

    CALL mysql.rds_show_configuration;

    SHOW BINARY LOGS;
"

#------------------------------------------------------------------------------
# 9. Replication 전용 패스워드 생성 및 저장
#------------------------------------------------------------------------------

echo "Preparing replication credentials..."

# shellcheck disable=SC2016
VERSION_COUNT=$(sm list-secret-version-ids \
    --secret-id "$REPL_SECRET_ARN" \
    --query 'length(Versions || `[]`)' \
    --output text)

if [ "$VERSION_COUNT" = "0" ]; then

    # MySQL SOURCE_PASSWORD 최대 32자
    REPL_PASSWORD="$(openssl rand -hex 14)Aa1!"

    printf '{"username":"soldining_repl","password":"%s"}\n' \
        "$REPL_PASSWORD" > "$WORK_DIR/repl-secret.json"

    sm put-secret-value \
        --secret-id "$REPL_SECRET_ARN" \
        --secret-string "file://$WORK_DIR/repl-secret.json" \
        >/dev/null

fi

# 기존 Secret이 있다면 재사용
REPL_PASSWORD=$(sm get-secret-value \
    --secret-id "$REPL_SECRET_ARN" \
    --query SecretString \
    --output text |
python3 -c '
import json, sys, re
secret = json.load(sys.stdin)
assert secret["username"] == "soldining_repl"
password = secret["password"]
assert re.fullmatch(r"[0-9a-f]{28}Aa1!", password)
print(password)
')

#------------------------------------------------------------------------------
# 10. RDS Replication 계정 생성
#------------------------------------------------------------------------------

echo "Creating replication account..."

if ! rds_mysql > /dev/null 2>"$WORK_DIR/account-error.log" <<SQL
CREATE USER IF NOT EXISTS 'soldining_repl'@'$REPLICA_IP'
IDENTIFIED BY '$REPL_PASSWORD'
REQUIRE SSL;

ALTER USER 'soldining_repl'@'$REPLICA_IP'
IDENTIFIED BY '$REPL_PASSWORD'
REQUIRE SSL;

GRANT REPLICATION SLAVE, REPLICATION CLIENT
ON *.*
TO 'soldining_repl'@'$REPLICA_IP';
SQL
then
    fail "Replication account creation failed."
fi

rds_mysql -e "
    SHOW GRANTS FOR 'soldining_repl'@'$REPLICA_IP';
"

# 복제 계정으로 RDS TLS 접속 테스트
printf '[client]\nuser=soldining_repl\npassword=%s\n' \
    "$REPL_PASSWORD" > "$WORK_DIR/repl.cnf"

docker cp \
    "$WORK_DIR/repl.cnf" \
    "$CONTAINER:$CONTAINER_TMP/repl.cnf"

docker exec "$CONTAINER" \
    chmod 600 "$CONTAINER_TMP/repl.cnf"

docker exec "$CONTAINER" mysql \
    --defaults-extra-file="$CONTAINER_TMP/repl.cnf" \
    --host="$RDS_HOST" \
    --port="$RDS_PORT" \
    --ssl-mode=VERIFY_IDENTITY \
    --ssl-ca="$RDS_CA" \
    -e "
        SELECT CURRENT_USER();
        SHOW SESSION STATUS LIKE 'Ssl_cipher';
    "


#------------------------------------------------------------------------------
# 11. RDS Full Dump (RDS 권한 제한 대응)
#------------------------------------------------------------------------------

echo "Exporting initial database..."

# InnoDB 테이블 여부 확인
NON_INNODB=$(rds_mysql -N -e "
    SELECT COUNT(*)
    FROM information_schema.tables
    WHERE table_schema='$DB_NAME'
      AND table_type='BASE TABLE'
      AND engine <> 'InnoDB';
")

[ "$NON_INNODB" = "0" ] ||
    fail "Non-InnoDB tables require another snapshot strategy."

# Binary Log File / Position 조회 함수
get_binlog_position() {

    local result
    local log_file
    local log_pos
    local rest

    result=$(rds_mysql -B -N -e \
        "SHOW BINARY LOG STATUS;") || return 1

    IFS=$'\t' read -r log_file log_pos rest <<< "$result"

    [[ "$log_file" =~ ^[a-zA-Z0-9._-]+$ ]] ||
        return 1

    [[ "$log_pos" =~ ^[0-9]+$ ]] ||
        return 1

    printf '%s %s\n' "$log_file" "$log_pos"
}

# Dump 도중 데이터가 변경되거나 Binary Log가 회전하면 재시도
MAX_DUMP_ATTEMPTS=5
DUMP_SUCCESS=false

for ATTEMPT in $(seq 1 "$MAX_DUMP_ATTEMPTS"); do

    echo "========================================"
    echo "Dump attempt: $ATTEMPT/$MAX_DUMP_ATTEMPTS"
    echo "========================================"

    # 이전 시도의 Dump 파일 제거
    rm -f "$WORK_DIR/full-dump.sql"

    # 1. Dump 이전 Binary Log 위치 확인
    BEFORE_COORDINATES=$(get_binlog_position) ||
        fail "Unable to read source binary log position."

    echo "Before Dump: $BEFORE_COORDINATES"

    # 2. RDS 데이터 Dump
    # RDS에서 제한되는 --source-data 옵션은 사용하지 않음
    docker exec "$CONTAINER" mysqldump \
        --defaults-extra-file="$CONTAINER_TMP/rds.cnf" \
        --host="$RDS_HOST" \
        --port="$RDS_PORT" \
        --ssl-mode=VERIFY_IDENTITY \
        --ssl-ca="$RDS_CA" \
        --single-transaction \
        --skip-lock-tables \
        --set-gtid-purged=OFF \
        --no-tablespaces \
        --skip-add-drop-table \
        --databases "$DB_NAME" \
        > "$WORK_DIR/full-dump.sql"

    [ -s "$WORK_DIR/full-dump.sql" ] ||
        fail "Dump file is empty."

    # 3. Dump 이후 Binary Log 위치 확인
    AFTER_COORDINATES=$(get_binlog_position) ||
        fail "Unable to read source binary log position."

    echo "After Dump : $AFTER_COORDINATES"

    # 4. Dump 전후 Binary Log 위치 일치 여부 검증
    if [ "$BEFORE_COORDINATES" = "$AFTER_COORDINATES" ]; then

        DUMP_SUCCESS=true
        echo "Binary log position consistency verified."
        break

    fi

    echo "WARNING: Binary log position changed during dump."
    echo "Discarding inconsistent dump."

    rm -f "$WORK_DIR/full-dump.sql"

    if [ "$ATTEMPT" -lt "$MAX_DUMP_ATTEMPTS" ]; then
        echo "Retrying dump..."
        sleep 5
    fi

done

[ "$DUMP_SUCCESS" = "true" ] ||
    fail "Unable to obtain a consistent dump. Stop application writes and retry."

#------------------------------------------------------------------------------
# 12. Replication 시작 Binary Log File / Position 설정
#------------------------------------------------------------------------------

read -r SOURCE_LOG_FILE SOURCE_LOG_POS <<< "$BEFORE_COORDINATES"

[[ "$SOURCE_LOG_FILE" =~ ^[a-zA-Z0-9._-]+$ ]] ||
    fail "Invalid source binary log file."

[[ "$SOURCE_LOG_POS" =~ ^[0-9]+$ ]] ||
    fail "Invalid source binary log position."

echo "Dump completed."
echo "Source Log File: $SOURCE_LOG_FILE"
echo "Source Log Position: $SOURCE_LOG_POS"

ls -lh "$WORK_DIR/full-dump.sql"


#------------------------------------------------------------------------------
# 13. EC2 MySQL 초기 데이터 적재
#------------------------------------------------------------------------------

echo "Importing initial database..."

WRITABLE=1

replica_mysql -e "
    SET GLOBAL super_read_only=OFF;
    SET GLOBAL read_only=OFF;
"

replica_mysql < "$WORK_DIR/full-dump.sql"

replica_mysql -e "
    SET GLOBAL read_only=ON;
    SET GLOBAL super_read_only=ON;
"

WRITABLE=0

replica_mysql -e "
    USE soldining;
    SHOW TABLES;
"

echo "Initial database import completed."

#------------------------------------------------------------------------------
# 14. Replication Source 구성
#------------------------------------------------------------------------------

echo "Configuring replication source..."

if ! replica_mysql >/dev/null 2>"$WORK_DIR/repl-error.log" <<SQL
CHANGE REPLICATION SOURCE TO
    SOURCE_HOST='$RDS_HOST',
    SOURCE_PORT=$RDS_PORT,
    SOURCE_USER='soldining_repl',
    SOURCE_PASSWORD='$REPL_PASSWORD',
    SOURCE_LOG_FILE='$SOURCE_LOG_FILE',
    SOURCE_LOG_POS=$SOURCE_LOG_POS,
    SOURCE_AUTO_POSITION=0,
    SOURCE_SSL=1,
    SOURCE_SSL_CA='$RDS_CA',
    SOURCE_SSL_VERIFY_SERVER_CERT=1,
    SOURCE_CONNECT_RETRY=10,
    SOURCE_RETRY_COUNT=0;

START REPLICA;
SQL
then
    fail "Replication source configuration failed."
fi

unset REPL_PASSWORD

#------------------------------------------------------------------------------
# 15. 최종 Replication 상태 검증
#------------------------------------------------------------------------------

verify_replication

configure_replica_was
