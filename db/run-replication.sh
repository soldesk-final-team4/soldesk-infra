# 역할 : MySQL EC2로 복제 실행 요청
# 실행위치 : GitHub Actions

#!/bin/bash
set -euo pipefail

#------------------------------------------------------------------------------
# 1. Terraform Output 조회
#------------------------------------------------------------------------------

AWS_REGION="${AWS_REGION:-ap-northeast-2}"

bash db/check-failover-state.sh

TF_OUTPUT=$(terraform -chdir=infra/aws output -json)

REPLICA_ID=$(jq -r \
    '.mysql_replica_instance_id.value // empty' \
    <<< "$TF_OUTPUT")

# Replica 기능을 비활성화한 경우 정상 종료
if [ -z "$REPLICA_ID" ]; then
    echo "MySQL Replica is disabled. Skipping replication."
    exit 0
fi

RDS_HOST=$(jq -er '.rds_address.value' <<< "$TF_OUTPUT")
RDS_PORT=$(jq -er '.rds_port.value' <<< "$TF_OUTPUT")

RDS_SECRET_ARN=$(jq -er \
    '.rds_secret_arn.value' <<< "$TF_OUTPUT")

REPL_SECRET_ARN=$(jq -er \
    '.mysql_replication_secret_arn.value' <<< "$TF_OUTPUT")

APP_SECRET_ARN=$(jq -er \
    '.mysql_replica_app_secret_arn.value' <<< "$TF_OUTPUT")    

REPLICA_IP=$(jq -er \
    '.mysql_replica_private_ip.value' <<< "$TF_OUTPUT")

DB_NAME=$(jq -er '.rds_db_name.value' <<< "$TF_OUTPUT")

echo "========================================"
echo "MySQL Replication Deployment"
echo "========================================"
echo "AWS Region  : $AWS_REGION"
echo "RDS Host    : $RDS_HOST"
echo "RDS Port    : $RDS_PORT"
echo "Replica ID  : $REPLICA_ID"
echo "Replica IP  : $REPLICA_IP"
echo "Database    : $DB_NAME"

#------------------------------------------------------------------------------
# 2. Replica SSM Online 상태 확인
#------------------------------------------------------------------------------

PING_STATUS=""

for i in $(seq 1 120); do

    PING_STATUS=$(aws ssm describe-instance-information \
        --region "$AWS_REGION" \
        --filters "Key=InstanceIds,Values=$REPLICA_ID" \
        --query 'InstanceInformationList[0].PingStatus' \
        --output text)

    if [ "$PING_STATUS" = "Online" ]; then
        echo "Replica SSM Agent is online."
        break
    fi

    echo "Waiting for Replica SSM Agent..."
    sleep 5

done

if [ "$PING_STATUS" != "Online" ]; then
    echo "ERROR: Replica SSM Agent is not online."
    exit 1
fi

#------------------------------------------------------------------------------
# 3. EC2에서 실행할 Shell Script 생성
#------------------------------------------------------------------------------


REMOTE_SCRIPT=$(
    cat <<'REMOTE_HEADER'
#!/bin/bash
set -euo pipefail
umask 077

SCRIPT_FILE=$(mktemp /tmp/sol-replication.XXXXXX)

trap 'rm -f "$SCRIPT_FILE"' EXIT

cat > "$SCRIPT_FILE" <<'SOL_REPLICATION_SCRIPT'
REMOTE_HEADER

    printf 'AWS_REGION=%q\n' "$AWS_REGION"
    printf 'RDS_HOST=%q\n' "$RDS_HOST"
    printf 'RDS_PORT=%q\n' "$RDS_PORT"
    printf 'RDS_SECRET_ARN=%q\n' "$RDS_SECRET_ARN"
    printf 'REPL_SECRET_ARN=%q\n' "$REPL_SECRET_ARN"
    printf 'REPLICA_IP=%q\n' "$REPLICA_IP"
    printf 'DB_NAME=%q\n' "$DB_NAME"
    printf 'APP_SECRET_ARN=%q\n' "$APP_SECRET_ARN"

    # WAS 계정 공통 함수 전달
    cat db/was-account-common.sh
    printf '\n'

    # 기존 Replication 스크립트 전달
    cat db/init-replication.sh

    printf '\nSOL_REPLICATION_SCRIPT\n'

    cat <<'REMOTE_FOOTER'

chmod 700 "$SCRIPT_FILE"

# Shell Script 문법 확인
bash -n "$SCRIPT_FILE"

# STDIN과 실행 스크립트를 분리하여 실행
bash "$SCRIPT_FILE" </dev/null

# 복제 완료 파일 검증
if [ ! -f /opt/sol-mysql/replication-complete ]; then
    echo "ERROR: Replication completion marker not found." >&2
    exit 1
fi

echo "Remote replication script completed successfully."

REMOTE_FOOTER
)


#------------------------------------------------------------------------------
# 4. SSM Command Parameter 생성
#------------------------------------------------------------------------------

PARAMETERS=$(jq -cn \
    --arg command "$REMOTE_SCRIPT" \
    '{
        commands: [$command],
        executionTimeout: ["1800"]
    }')

#------------------------------------------------------------------------------
# 5. SSM Run Command 실행
#------------------------------------------------------------------------------

COMMAND_ID=$(aws ssm send-command \
    --region "$AWS_REGION" \
    --instance-ids "$REPLICA_ID" \
    --document-name "AWS-RunShellScript" \
    --comment "Initialize Soldining MySQL Replication" \
    --timeout-seconds 120 \
    --parameters "$PARAMETERS" \
    --query 'Command.CommandId' \
    --output text)

echo "SSM Command ID: $COMMAND_ID"

#------------------------------------------------------------------------------
# 6. SSM 명령 실행 결과 확인
#------------------------------------------------------------------------------

for i in $(seq 1 400); do

    if RESULT=$(aws ssm get-command-invocation \
        --region "$AWS_REGION" \
        --command-id "$COMMAND_ID" \
        --instance-id "$REPLICA_ID" \
        --output json 2>&1); then

        STATUS=$(jq -r '.Status' <<< "$RESULT")

        echo "Replication Status: $STATUS"

        case "$STATUS" in


            Success)

                STDOUT=$(jq -r \
                    '.StandardOutputContent // ""' \
                    <<< "$RESULT")

                STDERR=$(jq -r \
                    '.StandardErrorContent // ""' \
                    <<< "$RESULT")

                RESPONSE_CODE=$(jq -r \
                    '.ResponseCode' \
                    <<< "$RESULT")

                printf '%s\n' "$STDOUT"

                if [ -n "$STDERR" ]; then
                    printf '%s\n' "$STDERR" >&2
                fi

                if [ "$RESPONSE_CODE" != "0" ]; then
                    echo "ERROR: SSM response code is not zero."
                    exit 1
                fi

                if ! grep -Fxq \
                    "Replication verification SUCCESS" \
                    <<< "$STDOUT"; then

                    echo "ERROR: Replication verification was not completed."
                    exit 1

                fi

                if ! grep -Fxq \
                    "Remote replication script completed successfully." \
                    <<< "$STDOUT"; then

                    echo "ERROR: Remote replication script did not finish."
                    exit 1

                fi

                if ! grep -Fxq \
                    "Replica WAS account verification SUCCESS" \
                    <<< "$STDOUT"; then

                    echo "ERROR: Replica WAS account verification missing."
                    exit 1

                fi                

                echo "MySQL replication completed."
                exit 0
                ;;


            Pending|InProgress|Delayed|Cancelling)
                ;;

            *)
                jq -r '.StandardOutputContent' <<< "$RESULT"
                jq -r '.StandardErrorContent' <<< "$RESULT"
                echo "ERROR: Replication initialization failed."
                exit 1
                ;;

        esac

    else

        if [[ "$RESULT" != *InvocationDoesNotExist* ]]; then
            echo "ERROR: Unable to retrieve SSM command status."
            exit 1
        fi

        echo "Waiting for SSM command invocation..."

    fi

    sleep 5

done

echo "ERROR: Replication command status check timed out."
exit 1
