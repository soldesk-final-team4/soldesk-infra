#!/bin/bash
# Runs from repository root on the GitHub Actions runner.
set -euo pipefail
AWS_REGION="${AWS_REGION:-ap-northeast-2}"
export AWS_REGION

# STEP 8.1: Failover type and manual approval
FAILOVER_TYPE=${FAILOVER_TYPE:-planned}
EXECUTION=${EXECUTION:-manual}
CONFIRM_FAILOVER=${CONFIRM_FAILOVER:-}

case "$FAILOVER_TYPE" in
    planned)
        [[ "$CONFIRM_FAILOVER" == PLANNED ]] || {
            echo 'Planned failover requires PLANNED.' >&2; exit 1;
        }
        ;;
    unplanned)
        [[ "$CONFIRM_FAILOVER" == ACCEPT_DATA_LOSS ]] || {
            echo 'Unplanned failover requires ACCEPT_DATA_LOSS.' >&2; exit 1;
        }
        ;;
    *)
        echo 'Invalid failover type' >&2
        exit 1
        ;;
esac

case "$EXECUTION" in
    manual) ;;
    automatic)
        [[ "$FAILOVER_TYPE" == unplanned ]] || {
            echo 'Automatic execution requires unplanned failover.' >&2; exit 1;
        }
        [[ "${AUTO_FAILOVER_ENABLED:-false}" == true &&
           "${AUTO_FAILOVER_ACCEPT_DATA_LOSS:-false}" == true ]] || {
            echo 'Automatic failover not explicitly enabled/accepted.' >&2; exit 1;
        }
        ;;
    *) echo 'Invalid execution type.' >&2; exit 1 ;;
esac

echo "Failover Type: $FAILOVER_TYPE"
echo "Execution: $EXECUTION"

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

# STEP 8.2: Additional outputs
RDS_SECRET_ARN=$(out rds_secret_arn)
RECOVERY=$(out rds_recovery_security_group_id)
RECOVERY_PG=$(out rds_recovery_parameter_group_name)
REPLICA_SG=$(out mysql_replica_security_group_id)

[[ "$(out db_failover_state_parameter_name)" == "$PARAMETER" ]]
aws_region() { aws --region "$AWS_REGION" --no-cli-pager "$@"; }
state() { aws_region ssm get-parameter --name "$PARAMETER" --query Parameter.Value --output text; }
set_state() {
    local value
    value=$(jq -cn --arg s "$1" --arg a "$2" --arg run "${GITHUB_RUN_ID:-}-${GITHUB_RUN_ATTEMPT:-}" \
        '{state:$s,secret_arn:$a} + (if $s == "EC2_PRIMARY" and ($run | test("^[0-9]+-[0-9]+$")) then {failover_run_id:$run} else {} end)')
    aws_region ssm put-parameter --name "$PARAMETER" --type String --overwrite --value "$value" >/dev/null
}
RDS_JSON() { aws_region rds describe-db-instances --db-instance-identifier "$RDS_ID" --query 'DBInstances[0]' --output json; }
is_quarantined() { jq -e --arg sg "$QUARANTINE" '.VpcSecurityGroups | length == 1 and .[0].VpcSecurityGroupId == $sg and .[0].Status == "active"' >/dev/null; }
run_remote() {
    local mode="$1" expected="$2" command parameters id result status
    # STEP 8.3: Pass only Secret ARNs, never passwords.
    command=$(
        printf '#!/bin/bash\n'
        printf 'export AWS_REGION=%q\n' "$AWS_REGION"
        printf 'export RDS_HOST=%q\n' "$RDS_HOST"
        printf 'export APP_SECRET_ARN=%q\n' "$APP_SECRET_ARN"
        printf 'export REPLICA_IP=%q\n' "$REPLICA_IP"
        printf 'export MODE=%q\n' "$mode"
        printf 'export FAILOVER_TYPE=%q\n' "$FAILOVER_TYPE"
        printf 'export RDS_APP_SECRET_ARN=%q\n' "$RDS_APP"
        printf 'export RDS_SECRET_ARN=%q\n' "$RDS_SECRET_ARN"
        cat db/promote-replica.sh
    )
    parameters=$(jq -cn --arg c "$command" '{commands:[$c],executionTimeout:["900"]}')
    id=$(aws_region ssm send-command --instance-ids "$REPLICA_ID" --document-name AWS-RunShellScript \
        --parameters "$parameters" --timeout-seconds 120 --query Command.CommandId --output text)
    echo "SSM command: $id ($mode)"
    for _ in $(seq 1 240); do
        if result=$(aws_region ssm get-command-invocation --command-id "$id" --instance-id "$REPLICA_ID" --output json 2>&1); then
            status=$(jq -r .Status <<< "$result")
            case "$status" in
                Success)
                    jq -r '.StandardOutputContent' <<< "$result"
                    jq -e '.ResponseCode == 0' <<< "$result" >/dev/null
                    jq -r '.StandardOutputContent' <<< "$result" | grep -Fx "$expected" >/dev/null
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

# STEP 8.4: Keep replication reachable while fencing RDS application writes.
prepare_planned_rds_fence() {
    echo 'Preparing planned RDS write fence'

    local sg
    local j
    local status
    local attempt
    local rebooted=0

    sg=$(aws_region ec2 describe-security-groups \
        --group-ids "$RECOVERY" \
        --query 'SecurityGroups[0]' \
        --output json)

    # Allow MySQL ingress only from the replica security group.
    jq -e --arg sg "$REPLICA_SG" '
        (.IpPermissions | length == 1) and
        (
            .IpPermissions[0] |
            .IpProtocol == "tcp" and
            .FromPort == 3306 and
            .ToPort == 3306 and
            (.UserIdGroupPairs | length == 1) and
            .UserIdGroupPairs[0].GroupId == $sg and
            (.IpRanges | length == 0) and
            (.Ipv6Ranges | length == 0) and
            (.PrefixListIds | length == 0)
        )
    ' <<< "$sg" >/dev/null

    # Do not apply unrelated pending instance modifications.
    j=$(RDS_JSON)
    jq -e '.DBInstanceStatus == "available" and (.PendingModifiedValues | length == 0)' \
        <<< "$j" >/dev/null

    # Recovery parameter group: read-only.
    aws_region rds modify-db-parameter-group \
        --db-parameter-group-name "$RECOVERY_PG" \
        --parameters \
        "ParameterName=read_only,ParameterValue=1,ApplyMethod=immediate" \
        >/dev/null

    # Apply recovery SG and parameter group.
    aws_region rds modify-db-instance \
        --db-instance-identifier "$RDS_ID" \
        --vpc-security-group-ids "$RECOVERY" \
        --db-parameter-group-name "$RECOVERY_PG" \
        --apply-immediately >/dev/null

    for attempt in $(seq 1 180); do
        j=$(RDS_JSON)

        if jq -e \
            --arg sg "$RECOVERY" \
            --arg pg "$RECOVERY_PG" '
            .DBInstanceStatus == "available" and
            (.PendingModifiedValues | length == 0) and
            (.VpcSecurityGroups | length == 1) and
            .VpcSecurityGroups[0].VpcSecurityGroupId == $sg and
            .VpcSecurityGroups[0].Status == "active" and
            (.DBParameterGroups | length == 1) and
            .DBParameterGroups[0].DBParameterGroupName == $pg
        ' <<< "$j" >/dev/null
        then
            status=$(jq -r '.DBParameterGroups[0].ParameterApplyStatus' <<< "$j")

            if [[ "$status" == in-sync ]]; then
                echo 'RDS recovery configuration applied.'
                return 0
            fi

            if [[ "$status" == pending-reboot && "$rebooted" == 0 ]]; then
                aws_region rds reboot-db-instance \
                    --db-instance-identifier "$RDS_ID" >/dev/null
                rebooted=1
            fi
        fi

        sleep 10
    done

    echo 'RDS write fence configuration failed.' >&2
    return 1
}

# One controller only: workflow shares concurrency group with infra CI/CD.
CURRENT=$(state)
jq -e --arg a "$RDS_APP" '.state == "NORMAL" and .secret_arn == $a' <<< "$CURRENT" >/dev/null
SG=$(aws_region ec2 describe-security-groups --group-ids "$QUARANTINE" --query 'SecurityGroups[0]' --output json)
jq -e '(.IpPermissions | length == 0) and (.IpPermissionsEgress | length == 0)' <<< "$SG" >/dev/null
# Consume the one-time automatic dispatch BEFORE live preflight.
if [[ "$EXECUTION" == automatic ]]; then
    bash db/auto-failover-control.sh claim
fi
run_remote preflight 'Replica preflight SUCCESS'

# Revalidate state and quarantine SG after preflight.
CURRENT=$(state)
jq -e --arg a "$RDS_APP" '.state == "NORMAL" and .secret_arn == $a' <<< "$CURRENT" >/dev/null
SG=$(aws_region ec2 describe-security-groups --group-ids "$QUARANTINE" --query 'SecurityGroups[0]' --output json)
jq -e '(.IpPermissions | length == 0) and (.IpPermissionsEgress | length == 0)' <<< "$SG" >/dev/null

# Manual and automatic runs invalidate any queued dispatch before changing DB state.
# On a failure, automation remains disarmed; no automatic retry.
bash db/auto-failover-control.sh disarm

# From here on, never revert the state automatically on failure.
set_state FAILING_OVER "$RDS_APP"
trap 'echo "Failover interrupted: leave FAILING_OVER; inspect RDS, SSM and EC2 before recovery." >&2' ERR
# STEP 8.5: Branch before applying the final quarantine SG.
case "$FAILOVER_TYPE" in
    planned)
        echo 'Executing planned failover'
        # Allow the WAS SSM state cache to expire.
        sleep 7
        prepare_planned_rds_fence
        run_remote planned-drain 'Planned drain SUCCESS'
        echo 'Planned source drain completed'
        ;;
    unplanned)
        echo 'Executing unplanned failover'
        sleep 7
        echo 'Source position cannot be guaranteed.'
        echo 'RPO is unknown.'
        ;;
esac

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
