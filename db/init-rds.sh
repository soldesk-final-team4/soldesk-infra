# 역할 : RDS Schema 초기화
# 실행위치 : Bastion EC2

#!/bin/bash
set -euo pipefail

echo "========================================"
echo "Soldining MySQL Schema Initialization"
echo "========================================"

#------------------------------------------------------------------------------
# 1. 필수 환경변수 확인
#------------------------------------------------------------------------------

: "${AWS_REGION:?AWS_REGION is required}"
: "${DB_HOST:?DB_HOST is required}"
: "${DB_PORT:?DB_PORT is required}"
: "${DB_SECRET_ARN:?DB_SECRET_ARN is required}"
: "${DDL_B64:?DDL_B64 is required}"


#------------------------------------------------------------------------------
# 2. Bastion 초기 설치 완료 대기
#------------------------------------------------------------------------------

if command -v cloud-init >/dev/null 2>&1; then
    echo "Waiting for cloud-init..."
    timeout 300 cloud-init status --wait
fi

for cmd in aws mysql jq curl base64; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "ERROR: Required command not found: $cmd"
        exit 1
    fi
done


#------------------------------------------------------------------------------
# 3. 임시 작업 디렉터리 생성
#------------------------------------------------------------------------------

umask 077

WORK_DIR=$(mktemp -d)

trap 'rm -rf "$WORK_DIR"' EXIT


#------------------------------------------------------------------------------
# 4. GitHub에서 전달받은 DDL 복원
#------------------------------------------------------------------------------

printf '%s' "$DDL_B64" | base64 -d \
    > "$WORK_DIR/schema.sql"

echo "DDL script prepared."


#------------------------------------------------------------------------------
# 5. Secrets Manager에서 DB 접속정보 조회
#------------------------------------------------------------------------------

echo "Retrieving database credentials..."

aws secretsmanager get-secret-value \
    --region "$AWS_REGION" \
    --secret-id "$DB_SECRET_ARN" \
    --query SecretString \
    --output text |
jq -er '
    select(.username and .password) |
    "[client]\nuser=" + (.username | @json) +
    "\npassword=" + (.password | @json)
' > "$WORK_DIR/mysql.cnf"

chmod 600 "$WORK_DIR/mysql.cnf"


#------------------------------------------------------------------------------
# 6. AWS RDS TLS 인증서 다운로드
#------------------------------------------------------------------------------

curl -fsSL --retry 3 \
    https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem \
    -o "$WORK_DIR/global-bundle.pem"


#------------------------------------------------------------------------------
# 7. MySQL 접속 명령 설정
#------------------------------------------------------------------------------

MYSQL_CMD=(
    mysql
    "--defaults-extra-file=$WORK_DIR/mysql.cnf"
    "--host=$DB_HOST"
    "--port=$DB_PORT"
    "--ssl"
    "--ssl-verify-server-cert"
    "--ssl-ca=$WORK_DIR/global-bundle.pem"
    "--default-character-set=utf8mb4"
    "--connect-timeout=10"
)


#------------------------------------------------------------------------------
# 8. RDS 접속 확인
#------------------------------------------------------------------------------

echo "Checking RDS connection..."

"${MYSQL_CMD[@]}" -e "SELECT 1;"


#------------------------------------------------------------------------------
# 9. DDL 실행
#------------------------------------------------------------------------------

echo "Executing schema.sql..."

"${MYSQL_CMD[@]}" < "$WORK_DIR/schema.sql"


#------------------------------------------------------------------------------
# 10. 테이블 생성 결과 확인
#------------------------------------------------------------------------------

echo "Checking database tables..."

"${MYSQL_CMD[@]}" -e "
    USE soldining;
    SHOW TABLES;
"

echo "========================================"
echo "DDL execution completed successfully."
echo "========================================"