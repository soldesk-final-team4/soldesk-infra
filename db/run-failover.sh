#!/bin/bash
# Runs from repository root on the GitHub Actions runner.
set -euo pipefail
AWS_REGION="${AWS_REGION:-ap-northeast-2}"
export AWS_REGION
PARAMETER=/soldesk/db/failover-state
TF_OUTPUT=$(terraform -chdir=infra/aws output -json)
out() { jq -er --arg key "$1" '.[$key].value | select(type == "string" and length > 0)' <<< "$TF_OUTPUT"; }
RDS_ID=$(out rds_instance_id)
RDS_HOST=$(out rds_address)
REPLICA_ID=$(out mysql_replica_instance_id)
REPLICA_IP=$(out mysql_replica_private_ip)
RDS_APP=$(out rds_app_secret_arn)
APP_SECRET_ARN=$(out mysql_replica_app_secret_arn)
QUARANTINE=$(out rds_quarantine_security_group_id)
[[ "$(out db_failover_state_parameter_name)" == "$PARAMETER" ]]
aws_region() { aws --region "$AWS_REGION" --no-cli-pager "$@"; }
state() { aws_region ssm get-parameter --name "$PARAMETER" --query Parameter.Value --output text; }
set_state() {
    local value
    value=$(jq -cn --arg s "$1" --arg a "$2" '{state:$s,secret_arn:$a}')
    aws_region ssm put-parameter --name "$PARAMETER" --type String --overwrite --value "$value" >/dev/null
}
RDS_JSON() { aws_region rds describe-db-instances --db-instance-identifier "$RDS_ID" --query 'DBInstances[0]' --output json; }
is_quarantined() { jq -e --arg sg "$QUARANTINE" '.VpcSecurityGroups | length == 1 and .[0].VpcSecurityGroupId == $sg and .[0].Status == "active"' >/dev/null; }
run_remote() {
    local mode="$1" expected="$2" command parameters id result status
    command=$(printf '#!/bin/bash\nexport AWS_REGION=%q RDS_HOST=%q APP_SECRET_ARN=%q REPLICA_IP=%q MODE=%q\n' \
        "$AWS_REGION" "$RDS_HOST" "$APP_SECRET_ARN" "$REPLICA_IP" "$mode"; cat db/promote-replica.sh)
    parameters=$(jq -cn --arg c "$command" '{commands:[$c],executionTimeout:["600"]}')
    id=$(aws_region ssm send-command --instance-ids "$REPLICA_ID" --document-name AWS-RunShellScript \
        --parameters "$parameters" --timeout-seconds 120 --query Command.CommandId --output text)
    echo "SSM command: $id ($mode)"
    for _ in $(seq 1 150); do
        if result=$(aws_region ssm get-command-invocation --command-id "$id" --instance-id "$REPLICA_ID" --output json 2>&1); then
            status=$(jq -r .Status <<< "$result")
            case "$status" in
                Success)
                    jq -r '.StandardOutputContent' <<< "$result"
                    jq -e '.ResponseCode == 0' <<< "$result" >/dev/null
                    jq -r '.StandardOutputContent' <<< "$result" | grep -Fxq "$expected"
                    return 0 ;;
                Pending|InProgress|Delayed|Cancelling) ;;
                *) jq -r '.StandardOutputContent,.StandardErrorContent' <<< "$result" >&2; return 1 ;;
            esac
        elif [[ "$result" != *InvocationDoesNotExist* ]]; then
            echo 'Cannot retrieve SSM command status.' >&2; return 1
        fi
        sleep 5
    done
    echo 'SSM command timed out; inspect actual remote state.' >&2; return 1
}

# One controller only: workflow shares concurrency group with infra CI/CD.
CURRENT=$(state)
jq -e --arg a "$RDS_APP" '.state == "NORMAL" and .secret_arn == $a' <<< "$CURRENT" >/dev/null
SG=$(aws_region ec2 describe-security-groups --group-ids "$QUARANTINE" --query 'SecurityGroups[0]' --output json)
jq -e '(.IpPermissions | length == 0) and (.IpPermissionsEgress | length == 0)' <<< "$SG" >/dev/null
run_remote preflight 'Replica preflight SUCCESS'
# From here on, never revert the state automatically on failure.
set_state FAILING_OVER "$RDS_APP"
trap 'echo "Failover interrupted: leave FAILING_OVER; inspect RDS, SSM and EC2 before recovery." >&2' ERR
CURRENT_RDS=$(RDS_JSON)
if ! is_quarantined <<< "$CURRENT_RDS"; then
    # RDS may refuse modifications in a real outage; do not promote in that case.
    jq -e '.DBInstanceStatus == "available" and (.PendingModifiedValues | length == 0)' <<< "$CURRENT_RDS" >/dev/null
    aws_region rds modify-db-instance --db-instance-identifier "$RDS_ID" \
        --vpc-security-group-ids "$QUARANTINE" --apply-immediately >/dev/null
    for _ in $(seq 1 120); do
        CURRENT_RDS=$(RDS_JSON)
        if is_quarantined <<< "$CURRENT_RDS" && [[ $(jq -r .DBInstanceStatus <<< "$CURRENT_RDS") == available ]]; then break; fi
        sleep 5
    done
fi
is_quarantined <<< "$CURRENT_RDS"
RDS_STATUS=$(jq -r .DBInstanceStatus <<< "$CURRENT_RDS")
case "$RDS_STATUS" in
    available) aws_region rds stop-db-instance --db-instance-identifier "$RDS_ID" >/dev/null ;;
    stopping|stopped) ;;
    *) echo "Cannot safely fence RDS in state $RDS_STATUS" >&2; exit 1 ;;
esac
for _ in $(seq 1 180); do
    CURRENT_RDS=$(RDS_JSON)
    if [[ $(jq -r .DBInstanceStatus <<< "$CURRENT_RDS") == stopped ]]; then break; fi
    sleep 5
done
jq -e '.DBInstanceStatus == "stopped"' <<< "$CURRENT_RDS" >/dev/null
is_quarantined <<< "$CURRENT_RDS"
run_remote promote 'Replica promotion SUCCESS'
# Recheck old primary fencing before publishing the new writer.
CURRENT_RDS=$(RDS_JSON)
jq -e '.DBInstanceStatus == "stopped"' <<< "$CURRENT_RDS" >/dev/null
is_quarantined <<< "$CURRENT_RDS"
set_state EC2_PRIMARY "$APP_SECRET_ARN"
trap - ERR
echo 'Failover complete: EC2_PRIMARY. Verify WAS and reservation writes.'
