#!/bin/bash
# Runs on the existing MySQL EC2 through SSM, as root.

set -euo pipefail
umask 077

: "${AWS_REGION:?}" "${RDS_HOST:?}" "${APP_SECRET_ARN:?}" "${REPLICA_IP:?}"

MODE=${MODE:-preflight}
FAILOVER_TYPE=${FAILOVER_TYPE:-planned}

[[ "$FAILOVER_TYPE" == planned ||
   "$FAILOVER_TYPE" == unplanned ]] || exit 1

[[ "$MODE" == preflight ||
   "$MODE" == planned-drain ||
   "$MODE" == promote ]] || exit 1

BASE=/opt/sol-mysql
CONTAINER=sol-mysql-replica

fail() {
    echo "ERROR: $*" >&2
    exit 1
}


# ======================================
# 중복 실행 및 잘못된 MODE 방지
# ======================================

if [[ "$MODE" == planned-drain &&
      "$FAILOVER_TYPE" != planned ]]; then
    fail 'planned-drain requires planned failover.'
fi

exec 9>"$BASE/replication.lock"

flock -n 9 ||
    fail 'Replication or promotion is running.'

[[ -f "$BASE/bootstrap-complete" &&
   -s "$BASE/replication-complete" ]] ||
    fail 'Replica initialization incomplete.'

[[ ! -e "$BASE/promotion-started" ]] ||
    fail 'Previous promotion exists; manual recovery required.'


# ======================================
# EC2 MySQL 접속 함수
# ======================================

mysql_local() {

    docker exec -i "$CONTAINER" mysql \
        --defaults-extra-file=/run/secrets/mysql-client.cnf \
        "$@"
}

field() {

    awk -v k="$1" \
        '$1 == k ":" {print $2; exit}' <<< "$STATUS"
}


# ======================================
# Replica 상태 공통 검증
# ======================================

replica_check() {

    STATUS=$(mysql_local -e 'SHOW REPLICA STATUS\G')

    [[ -n "$STATUS" ]] ||
        fail 'Replica channel does not exist.'

    [[ "$(grep -c 'row \*\*\*' <<< "$STATUS")" == 1 ]] ||
        fail 'Expected a single replication channel.'

    [[ "$(field Source_Host)" == "$RDS_HOST" ]] ||
        fail 'Unexpected replication source.'

    [[ "$(field Source_UUID)" == \
        "$(cat "$BASE/replication-complete")" ]] ||
        fail 'Unexpected source UUID.'

    [[ "$(field Source_User)" == soldining_repl ]] ||
        fail 'Unexpected replication user.'

    [[ "$(field Replicate_Wild_Do_Table)" == 'soldining.%' ]] ||
        fail 'Unexpected replication filter.'

    [[ "$(field Replica_SQL_Running)" == Yes ]] ||
        fail 'Replica SQL thread is not running.'

    [[ "$(field Last_SQL_Errno)" == 0 ]] ||
        fail 'Replication SQL error detected.'

    [[ "$(mysql_local -N -B -e \
        'SELECT @@server_id,@@read_only,@@super_read_only,@@log_bin;')" \
        == $'2002\t1\t1\t1' ]] ||
        fail 'Unexpected replica role.'
}


# ======================================
# [MODIFIED] Replica 초기 상태 검증
#
# planned-drain에서는 복제 정상화 대기 후
# replica_check를 수행한다.
# ======================================

if [[ "$MODE" != planned-drain ]]; then

    replica_check

else

    [[ "$(mysql_local -N -B -e \
        'SELECT @@server_id,@@read_only,@@super_read_only,@@log_bin;')" \
        == $'2002\t1\t1\t1' ]] ||
        fail 'Unexpected replica role before planned drain.'

fi


# ======================================
# 임시 작업 디렉터리 및 정리 함수
# ======================================

WORK=$(mktemp -d)
REMOTE_TMP=''

cleanup() {

    if [[ -n "$REMOTE_TMP" ]]; then

        docker exec "$CONTAINER" \
            rm -rf "$REMOTE_TMP" \
            >/dev/null 2>&1 || true

    fi

    rm -rf "$WORK"
}

trap cleanup EXIT


# ======================================
# EC2 Application Secret 검증
# ======================================

aws secretsmanager get-secret-value \
    --region "$AWS_REGION" \
    --secret-id "$APP_SECRET_ARN" \
    --query SecretString \
    --output text \
    --no-cli-pager |
    python3 -c '
import json
import sys

s = json.load(sys.stdin)

if (
    s["host"] != sys.argv[1]
    or s["username"] != "soldining_app"
    or s.get("dbname") != "soldining"
    or int(s["port"]) != 3306
    or not s.get("ca_pem")
):
    raise SystemExit("Unexpected replica app secret")

print("[client]\nuser=soldining_app\npassword=" + json.dumps(s["password"]))
' "$REPLICA_IP" > "$WORK/client.cnf"


REMOTE_TMP=$(docker exec "$CONTAINER" \
    mktemp -d /tmp/sol-promote.XXXXXX)

docker cp \
    "$WORK/client.cnf" \
    "$CONTAINER:$REMOTE_TMP/client.cnf"

docker exec "$CONTAINER" \
    chmod 600 "$REMOTE_TMP/client.cnf"


# ======================================
# EC2 Application 계정 접속 함수
# ======================================

app_mysql() {

    docker exec "$CONTAINER" mysql \
        --defaults-extra-file="$REMOTE_TMP/client.cnf" \
        --host="$REPLICA_IP" \
        --port=3306 \
        --protocol=TCP \
        --ssl-mode=VERIFY_IDENTITY \
        --ssl-ca=/etc/sol-tls/ca.pem \
        --connect-timeout=10 \
        --database=soldining \
        "$@"
}


# ======================================
# RDS 접속용 인증정보 생성
# ======================================

prepare_rds_client() {

    local arn="$1"
    local name="$2"

    aws secretsmanager get-secret-value \
        --region "$AWS_REGION" \
        --secret-id "$arn" \
        --query SecretString \
        --output text \
        --no-cli-pager |
        python3 -c '
import json
import sys

s = json.load(sys.stdin)

print("[client]")
print("user=" + json.dumps(s["username"]))
print("password=" + json.dumps(s["password"]))
' > "$WORK/$name.cnf"

    chmod 600 "$WORK/$name.cnf"

    docker cp \
        "$WORK/$name.cnf" \
        "$CONTAINER:$REMOTE_TMP/$name.cnf"

    docker exec "$CONTAINER" \
        chmod 600 "$REMOTE_TMP/$name.cnf"
}


# ======================================
# RDS SQL 직접 접속 함수
# ======================================

rds_query() {

    local name="$1"
    shift

    timeout 25s docker exec "$CONTAINER" mysql \
        --defaults-extra-file="$REMOTE_TMP/$name.cnf" \
        --host="$RDS_HOST" \
        --port=3306 \
        --protocol=TCP \
        --ssl-mode=VERIFY_IDENTITY \
        --ssl-ca=/etc/sol-tls/rds-global-bundle.pem \
        --connect-timeout=5 \
        "$@"
}


# ======================================
# Unplanned Failover 장애 검증
# ======================================

verify_unplanned_failure() {

    : "${RDS_APP_SECRET_ARN:?}"

    prepare_rds_client "$RDS_APP_SECRET_ARN" rds-app

    local attempt

    for attempt in 1 2 3; do

        echo "Checking RDS connectivity: $attempt/3"

        if rds_query rds-app \
            --database=soldining \
            -N -B -e 'SELECT 1;' \
            > /dev/null 2> "$WORK/rds-probe.err"
        then

            fail 'RDS is reachable. Unplanned failover refused.'

        fi

        # 인증 오류 및 비정상 SQL 오류를
        # 실제 네트워크 장애로 오인하지 않음.
        grep -Eq '^ERROR (2002|2003|2013|2055) \(' \
            "$WORK/rds-probe.err" ||
            fail 'Unclassified RDS connection failure.'

        replica_check

        case "$(field Last_IO_Errno)" in

            0|2002|2003|2013|2055)
                ;;

            *)
                fail 'Unexpected replication IO error.'
                ;;

        esac

        echo "RDS transport failure confirmed: $attempt/3"

        if [[ "$attempt" != 3 ]]; then
            sleep 20
        fi

    done

    echo 'WARNING: Source data loss is possible.'
    echo 'WARNING: Actual RPO is unknown.'
}


# ======================================
# [NEW] Planned Failover 최종 데이터 동기화
#
# RDS 쓰기 차단 이후 최종 Binary Log 위치까지
# EC2 MySQL에 적용되었는지 검증한다.
# ======================================

planned_drain() {

    : "${RDS_SECRET_ARN:?}"

    local SOURCE_UUID
    local COORD
    local FINAL_COORD
    local LOG_FILE
    local LOG_POS
    local EXTRA
    local RESULT
    local attempt
    local healthy=0

    prepare_rds_client "$RDS_SECRET_ARN" rds-admin


    # ----------------------------------
    # RDS Read Only 적용 여부 확인
    # ----------------------------------

    [[ "$(rds_query rds-admin -N -B \
        -e 'SELECT @@read_only;')" == 1 ]] ||
        fail 'RDS is not read-only.'

    SOURCE_UUID=$(rds_query rds-admin \
        -N -B -e 'SELECT @@server_uuid;')

    [[ -n "$SOURCE_UUID" &&
       "$SOURCE_UUID" == "$(cat "$BASE/replication-complete")" ]] ||
        fail 'Unexpected RDS source UUID.'

    echo "RDS source UUID: $SOURCE_UUID"


    # ----------------------------------
    # RDS 재시작 또는 설정 변경 이후
    # 정방향 CDC 정상화 대기
    # 최대 약 5분 + SQL 조회 시간
    # ----------------------------------

    echo 'Waiting for forward replication recovery.'

    for attempt in $(seq 1 60); do

        STATUS=$(mysql_local -e 'SHOW REPLICA STATUS\G')

        if [[ "$(field Source_UUID)" == "$SOURCE_UUID" &&
              "$(field Replica_IO_Running)" == Yes &&
              "$(field Replica_SQL_Running)" == Yes &&
              "$(field Last_IO_Errno)" == 0 &&
              "$(field Last_SQL_Errno)" == 0 ]]
        then

            healthy=1

            echo 'Forward replication is healthy.'

            break

        fi

        echo "Waiting for replication recovery: $attempt/60"

        sleep 5

    done

    [[ "$healthy" == 1 ]] ||
        fail 'Forward replication did not recover.'

    replica_check


    # ----------------------------------
    # RDS 최종 Binary Log 위치 확인
    # ----------------------------------

    COORD=$(rds_query rds-admin \
        -N -B -e 'SHOW BINARY LOG STATUS;')

    IFS=$'\t' read -r LOG_FILE LOG_POS EXTRA <<< "$COORD"

    [[ "$LOG_FILE" =~ ^[a-zA-Z0-9._-]+$ &&
       "$LOG_POS" =~ ^[0-9]+$ ]] ||
        fail 'Invalid source binary log position.'

    echo "Final RDS coordinate: $LOG_FILE / $LOG_POS"


    # ----------------------------------
    # EC2 MySQL에 최종 위치까지 적용 대기
    # 최대 120초
    # ----------------------------------

    RESULT=$(mysql_local -N -B -e \
        "SELECT SOURCE_POS_WAIT('$LOG_FILE', $LOG_POS, 120);")

    [[ "$RESULT" =~ ^[0-9]+$ ]] ||
        fail "Source position wait failed: $RESULT"

    replica_check


    # ----------------------------------
    # Source Read Only 상태 재확인
    # ----------------------------------

    [[ "$(rds_query rds-admin -N -B \
        -e 'SELECT @@read_only;')" == 1 ]] ||
        fail 'RDS read-only fence was lost.'


    # ----------------------------------
    # Source UUID 재확인
    # ----------------------------------

    [[ "$(rds_query rds-admin -N -B \
        -e 'SELECT @@server_uuid;')" == "$SOURCE_UUID" ]] ||
        fail 'RDS source identity changed during cutover.'


    # ----------------------------------
    # Binary Log 위치 변경 여부 확인
    # 변경되었으면 승격 중단
    # ----------------------------------

    FINAL_COORD=$(rds_query rds-admin \
        -N -B -e 'SHOW BINARY LOG STATUS;')

    [[ "$COORD" == "$FINAL_COORD" ]] ||
        fail 'Source binary log advanced during cutover.'

    echo "Applied source coordinate: $LOG_FILE / $LOG_POS"

    echo 'Planned drain SUCCESS'
}


# ======================================
# [NEW] 공통 Relay Log Drain 함수
# Planned / Unplanned Failover 공통 사용
# ======================================

drain_received_relay_logs() {

    local RESULT
    local DRAINED=false
    local attempt

    replica_check

    # 새 이벤트 수신 중지
    # SQL Thread는 계속 실행
    mysql_local -e 'STOP REPLICA IO_THREAD;'

    STATUS=$(mysql_local -e 'SHOW REPLICA STATUS\G')

    [[ "$(field Replica_IO_Running)" == No ]] ||
        fail 'Replica IO thread did not stop.'

    [[ "$(field Replica_SQL_Running)" == Yes ]] ||
        fail 'Replica SQL thread is not running.'

    [[ "$(field Last_SQL_Errno)" == 0 ]] ||
        fail 'Replica SQL error detected.'

    RECEIVE_FILE=$(field Source_Log_File)
    RECEIVE_POS=$(field Read_Source_Log_Pos)

    [[ "$RECEIVE_FILE" =~ ^[a-zA-Z0-9._-]+$ &&
       "$RECEIVE_POS" =~ ^[0-9]+$ ]] ||
        fail 'Invalid received binlog coordinate.'

    echo "Received coordinate: $RECEIVE_FILE / $RECEIVE_POS"


    # ----------------------------------
    # 수신된 Relay Log 적용 대기
    # ----------------------------------

    RESULT=$(mysql_local -N -B -e \
        "SELECT SOURCE_POS_WAIT('$RECEIVE_FILE', $RECEIVE_POS, 120);")

    [[ "$RESULT" =~ ^[0-9]+$ ]] ||
        fail "Relay log drain failed: $RESULT"


    # ----------------------------------
    # Parallel Worker 포함 적용 완료 확인
    # 기존 안전장치 유지
    # ----------------------------------

    for attempt in $(seq 1 30); do

        STATUS=$(mysql_local -e 'SHOW REPLICA STATUS\G')

        [[ "$(field Replica_IO_Running)" == No &&
           "$(field Replica_SQL_Running)" == Yes &&
           "$(field Last_SQL_Errno)" == 0 ]] ||
            fail 'Replica unhealthy during drain.'

        if [[ "$(field Relay_Source_Log_File)" == "$RECEIVE_FILE" &&
              "$(field Exec_Source_Log_Pos)" == "$RECEIVE_POS" &&
              "$STATUS" == *'read all relay log'* ]]; then

            DRAINED=true

            break

        fi

        sleep 2

    done

    [[ "$DRAINED" == true ]] ||
        fail 'Relay log drain unconfirmed.'

    printf '%s\n' "$STATUS" \
        > "$BASE/pre-promotion-status.txt"

    echo 'Relay log drain SUCCESS'
}


# ======================================
# EC2 Application SQL 연결 검증
# ======================================

app_mysql \
    -e 'SELECT COUNT(*) FROM restaurants;' \
    >/dev/null


# ======================================
# [MODIFIED] Preflight 검증
# Planned / Unplanned 분기 처리
# ======================================

if [[ "$MODE" == preflight ]]; then

    replica_check

    case "$FAILOVER_TYPE" in

        planned)

            echo 'Running planned failover preflight.'

            [[ "$(field Replica_IO_Running)" == Yes ]] ||
                fail 'Replica IO thread is not running.'

            [[ "$(field Last_IO_Errno)" == 0 ]] ||
                fail 'Replication IO error detected.'

            LAG=$(field Seconds_Behind_Source)

            [[ "$LAG" =~ ^[0-9]+$ ]] ||
                fail 'Replication lag is unknown.'

            (( LAG <= 5 )) ||
                fail "Replication lag too high: $LAG"

            echo "Planned preflight lag: $LAG seconds"

            ;;

        unplanned)

            echo 'Running unplanned failover preflight.'

            verify_unplanned_failure

            ;;

    esac

    echo 'Replica preflight SUCCESS'

    exit 0

fi


# ======================================
# [NEW] Planned Drain 실행 분기
#
# 실제 Primary 승격은 수행하지 않는다.
# 최종 데이터 동기화 검증 후 종료한다.
# ======================================

if [[ "$MODE" == planned-drain ]]; then

    planned_drain

    exit 0

fi


# ======================================
# 잘못된 MODE의 실제 승격 방지
# ======================================

[[ "$MODE" == promote ]] ||
    fail "Mode '$MODE' is not implemented for promotion."


# ======================================
# EC2 Primary 승격
#
# The caller must have verified that
# RDS is quarantined AND stopped.
# ======================================

touch "$BASE/promotion-started"

# ======================================
# [NEW] 공통 Relay Log Drain 실행
# ======================================

RECEIVE_FILE=''
RECEIVE_POS=''

drain_received_relay_logs


# ======================================
# 복제 중단 및 최종 Checkpoint 검증
# ======================================

mysql_local -e 'STOP REPLICA;'

STATUS=$(mysql_local -e 'SHOW REPLICA STATUS\G')

[[ "$(field Replica_IO_Running)" == No &&
   "$(field Replica_SQL_Running)" == No &&
   "$(field Last_SQL_Errno)" == 0 &&
   "$(field Relay_Source_Log_File)" == "$RECEIVE_FILE" &&
   "$(field Exec_Source_Log_Pos)" == "$RECEIVE_POS" ]] ||
    fail 'Final replication checkpoint mismatch.'


printf '%s\n' "$STATUS" \
    > "$BASE/pre-promotion-status.txt"

printf 'Received/applied source position: %s %s\n' \
    "$RECEIVE_FILE" "$RECEIVE_POS"


# ======================================
# 기존 복제 설정 제거
# ======================================

mysql_local -e 'RESET REPLICA ALL;'


# ======================================
# EC2 Primary 승격 이전 Binlog 위치 저장
# Failback 시 활용
# ======================================

mysql_local -N -B -e 'SHOW BINARY LOG STATUS;' \
    > "$BASE/promotion-binlog-position.txt"

test -s "$BASE/promotion-binlog-position.txt"


# ======================================
# EC2 MySQL Write 활성화
# ======================================

mysql_local -e '
    SET PERSIST super_read_only=OFF;
    SET PERSIST read_only=OFF;
'


# ======================================
# Primary 승격 결과 검증
# ======================================

[[ -z "$(mysql_local -e 'SHOW REPLICA STATUS\G')" ]] ||
    fail 'Replication channel remains.'

[[ "$(mysql_local -N -B -e \
    'SELECT @@read_only,@@super_read_only;')" == $'0\t0' ]] ||
    fail 'Primary not writable.'


# ======================================
# Application 계정 Write 권한 검증
# 실제 데이터 변경 없이 ROLLBACK
# ======================================

app_mysql -e '
    START TRANSACTION;
    UPDATE reservations SET status=status WHERE 1=0;
    ROLLBACK;
'


# ======================================
# Primary 승격 완료
# ======================================

touch "$BASE/primary-promoted"

echo 'Replica promotion SUCCESS'
