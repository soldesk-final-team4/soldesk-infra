#!/bin/bash

#------------------------------------------------------------------------------
# WAS Secret 생성 및 기존 Secret 재사용
#------------------------------------------------------------------------------

prepare_was_secret() {

    local arn="$1"
    local host="$2"
    local port="$3"
    local ca_file="${4:-}"
    local version_count

    version_count=$(aws secretsmanager list-secret-version-ids \
        --region "$AWS_REGION" \
        --secret-id "$arn" \
        --query 'length(Versions || `[]`)' \
        --output text)

    rm -f "$WORK_DIR/was-existing.json"
    rm -f "$WORK_DIR/was-secret-changed"

    if [ "$version_count" != "0" ]; then

        aws secretsmanager get-secret-value \
            --region "$AWS_REGION" \
            --secret-id "$arn" \
            --query SecretString \
            --output text \
            > "$WORK_DIR/was-existing.json"

    fi

    python3 - "$WORK_DIR" "$host" "$port" "$ca_file" <<'PY'
import json
import secrets
import re
import sys
from pathlib import Path

work = Path(sys.argv[1])
host = sys.argv[2]
port = int(sys.argv[3])
ca_file = sys.argv[4]

existing = work / "was-existing.json"

old = None

if existing.exists():
    old = json.loads(existing.read_text())

    if old["username"] != "soldining_app":
        raise RuntimeError("Unexpected WAS account")

    password = old["password"]
else:
    password = secrets.token_hex(24) + "Aa1!"

if not re.fullmatch(r"[0-9a-f]{48}Aa1!", password):
    raise RuntimeError("Unexpected WAS password format")

secret = {
    "username": "soldining_app",
    "password": password,
    "host": host,
    "port": port,
    "dbname": "soldining",
    "db_role": "replica" if ca_file else "primary"
}

if ca_file:
    secret["ca_pem"] = Path(ca_file).read_text()

(work / "was-secret.json").write_text(json.dumps(secret))

(work / "was-client.cnf").write_text(
    "[client]\n"
    "user=soldining_app\n"
    f'password="{password}"\n'
)

if old != secret:
    (work / "was-secret-changed").touch()
PY

    chmod 600 "$WORK_DIR/was-secret.json"
    chmod 600 "$WORK_DIR/was-client.cnf"

    if [ -f "$WORK_DIR/was-secret-changed" ]; then

        aws secretsmanager put-secret-value \
            --region "$AWS_REGION" \
            --secret-id "$arn" \
            --secret-string "file://$WORK_DIR/was-secret.json" \
            >/dev/null

        echo "WAS Secret initialized or updated."

    else

        echo "Existing WAS Secret reused."

    fi

}


#------------------------------------------------------------------------------
# WAS 계정 생성 및 권한 설정 SQL
#------------------------------------------------------------------------------

was_account_sql() {

    python3 - "$WORK_DIR/was-secret.json" "$1" <<'PY'
import json
import sys

secret = json.load(open(sys.argv[1]))
password = secret["password"]
reset_password = sys.argv[2] == "1"

# 계정 관리 SQL이 soldining DB 복제 필터에
# 포함되지 않도록 기본 DB를 mysql로 지정
print("USE mysql;")

if reset_password:

    print(
        "CREATE USER IF NOT EXISTS "
        "'soldining_app'@'%' "
        f"IDENTIFIED BY '{password}' REQUIRE SSL;"
    )

    print(
        "ALTER USER 'soldining_app'@'%' "
        f"IDENTIFIED BY '{password}' REQUIRE SSL;"
    )

else:
    print(
        "ALTER USER 'soldining_app'@'%' REQUIRE SSL;"
    )

print(
    "GRANT SELECT, INSERT, UPDATE, DELETE "
    "ON soldining.* TO 'soldining_app'@'%';"
)
PY

}