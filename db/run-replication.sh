# 역할 : MySQL EC2로 복제 실행 요청
# 실행위치 : GitHub Actions

#!/bin/bash
set -euo pipefail

#------------------------------------------------------------------------------
# 1. Terraform Output 조회
#------------------------------------------------------------------------------

AWS_REGION="${AWS_REGION:-ap-northeast-2}"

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
    printf "bash <<'SOL_REPLICATION_SCRIPT'\n"

    printf 'AWS_REGION=%q\n' "$AWS_REGION"
    printf 'RDS_HOST=%q\n' "$RDS_HOST"
    printf 'RDS_PORT=%q\n' "$RDS_PORT"
    printf 'RDS_SECRET_ARN=%q\n' "$RDS_SECRET_ARN"
    printf 'REPL_SECRET_ARN=%q\n' "$REPL_SECRET_ARN"
    printf 'REPLICA_IP=%q\n' "$REPLICA_IP"
    printf 'DB_NAME=%q\n' "$DB_NAME"

    cat db/init-replication.sh

    printf '\nSOL_REPLICATION_SCRIPT\n'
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
                jq -r '.StandardOutputContent' <<< "$RESULT"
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
