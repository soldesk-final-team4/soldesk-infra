# 역할 : Bastion으로 DDL 실행 요청
# 실행위치 : Github Action

#!/bin/bash
set -euo pipefail

#------------------------------------------------------------------------------
# 1. Terraform Output 조회
#------------------------------------------------------------------------------

AWS_REGION="${AWS_REGION:-ap-northeast-2}"

bash db/check-failover-state.sh

DB_HOST=$(terraform -chdir=infra/aws output -raw rds_address)

DB_PORT=$(terraform -chdir=infra/aws output -raw rds_port)

DB_SECRET_ARN=$(terraform -chdir=infra/aws output -raw rds_secret_arn)

BASTION_ID=$(terraform -chdir=infra/aws output -raw bastion_instance_id)

APP_SECRET_ARN=$(terraform -chdir=infra/aws output -raw rds_app_secret_arn)

echo "========================================"
echo "RDS Schema Deployment"
echo "========================================"
echo "AWS Region : $AWS_REGION"
echo "RDS Host   : $DB_HOST"
echo "RDS Port   : $DB_PORT"
echo "Bastion ID : $BASTION_ID"


#------------------------------------------------------------------------------
# 2. Bastion SSM Online 상태 확인
#------------------------------------------------------------------------------

PING_STATUS=""

for i in $(seq 1 60); do

    PING_STATUS=$(aws ssm describe-instance-information \
        --region "$AWS_REGION" \
        --filters "Key=InstanceIds,Values=$BASTION_ID" \
        --query 'InstanceInformationList[0].PingStatus' \
        --output text)

    if [ "$PING_STATUS" = "Online" ]; then
        echo "Bastion SSM Agent is online."
        break
    fi

    echo "Waiting for Bastion SSM Agent..."
    sleep 5

done

if [ "$PING_STATUS" != "Online" ]; then
    echo "ERROR: Bastion SSM Agent is not online."
    exit 1
fi


#------------------------------------------------------------------------------
# 3. SQL 스크립트 Base64 변환
#------------------------------------------------------------------------------

DDL_B64=$(base64 -w 0 db/schema.sql)


#------------------------------------------------------------------------------
# 4. Bastion에서 실행할 Shell Script 구성
#------------------------------------------------------------------------------

#------------------------------------------------------------------------------
# 4. Bastion에서 실행할 Shell Script 구성
#------------------------------------------------------------------------------

REMOTE_SCRIPT=$(
    cat <<'REMOTE_HEADER'
#!/bin/bash
set -euo pipefail
umask 077

SCRIPT_FILE=$(mktemp /tmp/sol-ddl.XXXXXX)

trap 'rm -f "$SCRIPT_FILE"' EXIT

cat > "$SCRIPT_FILE" <<'SOL_DDL_SCRIPT'
REMOTE_HEADER

    printf 'AWS_REGION=%q\n' "$AWS_REGION"
    printf 'DB_HOST=%q\n' "$DB_HOST"
    printf 'DB_PORT=%q\n' "$DB_PORT"
    printf 'DB_SECRET_ARN=%q\n' "$DB_SECRET_ARN"
    printf 'APP_SECRET_ARN=%q\n' "$APP_SECRET_ARN"
    printf 'DDL_B64=%q\n' "$DDL_B64"

    # WAS 계정 공통 함수 전달
    cat db/was-account-common.sh
    printf '\n'

    # 기존 RDS 초기화 스크립트 전달
    cat db/init-rds.sh

    printf '\nSOL_DDL_SCRIPT\n'

    cat <<'REMOTE_FOOTER'

chmod 700 "$SCRIPT_FILE"

bash -n "$SCRIPT_FILE"

bash "$SCRIPT_FILE" </dev/null

echo "Remote RDS initialization completed."

REMOTE_FOOTER
)


#------------------------------------------------------------------------------
# 5. SSM Command Parameter 생성
#------------------------------------------------------------------------------

PARAMETERS=$(jq -cn \
    --arg command "$REMOTE_SCRIPT" \
    '{
        commands: [$command],
        executionTimeout: ["600"]
    }')


#------------------------------------------------------------------------------
# 6. SSM Run Command 실행
#------------------------------------------------------------------------------

COMMAND_ID=$(aws ssm send-command \
    --region "$AWS_REGION" \
    --instance-ids "$BASTION_ID" \
    --document-name "AWS-RunShellScript" \
    --comment "Initialize Soldining MySQL Schema" \
    --timeout-seconds 120 \
    --parameters "$PARAMETERS" \
    --query 'Command.CommandId' \
    --output text)

echo "SSM Command ID: $COMMAND_ID"


#------------------------------------------------------------------------------
# 7. SSM 명령 실행 결과 확인
#------------------------------------------------------------------------------

for i in $(seq 1 150); do

    if RESULT=$(aws ssm get-command-invocation \
        --region "$AWS_REGION" \
        --command-id "$COMMAND_ID" \
        --instance-id "$BASTION_ID" \
        --output json 2>&1); then

        STATUS=$(jq -r '.Status' <<< "$RESULT")

        echo "DDL Status: $STATUS"

        case "$STATUS" in

            Success)

                STDOUT=$(jq -r \
                    '.StandardOutputContent // ""' <<< "$RESULT")

                STDERR=$(jq -r \
                    '.StandardErrorContent // ""' <<< "$RESULT")

                RESPONSE_CODE=$(jq -r \
                    '.ResponseCode' <<< "$RESULT")

                printf '%s\n' "$STDOUT"

                if [ -n "$STDERR" ]; then
                    printf '%s\n' "$STDERR" >&2
                fi

                [ "$RESPONSE_CODE" = "0" ] || exit 1

                grep -Fxq "Primary WAS account verification SUCCESS" \
                    <<< "$STDOUT" || {
                        echo "ERROR: Primary WAS account verification missing."
                        exit 1
                    }

                grep -Fxq "DDL execution completed successfully." \
                    <<< "$STDOUT" || {
                        echo "ERROR: DDL verification missing."
                        exit 1
                    }

                grep -Fxq "Remote RDS initialization completed." \
                    <<< "$STDOUT" || {
                        echo "ERROR: Remote script did not complete."
                        exit 1
                    }

                echo "Database initialization completed."
                exit 0
                ;;

            Pending|InProgress|Delayed|Cancelling)
                ;;

            *)
                jq -r '.StandardOutputContent' <<< "$RESULT"
                jq -r '.StandardErrorContent' <<< "$RESULT"
                echo "ERROR: DDL execution failed."
                exit 1
                ;;

        esac

    else

        if [[ "$RESULT" != *InvocationDoesNotExist* ]]; then
            printf '%s\n' "$RESULT" >&2
            exit 1
        fi

        echo "Waiting for SSM command invocation..."

    fi

    sleep 5

done

echo "ERROR: SSM command status check timed out."
exit 1