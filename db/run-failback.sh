#!/bin/bash
# Controller: GitHub Actions runner, from repository root. No DB credentials here.
set -Eeuo pipefail
umask 077
cd "$(dirname "${BASH_SOURCE[0]}")/.."
AWS_REGION=${AWS_REGION:-ap-northeast-2}
export AWS_REGION
OP=${1:-status}
REVIEWED=${RDS_DATA_REVIEWED:-false}
CONFIRM=${CONFIRM_FAILBACK:-}
APPROVED_RUN_ID=${APPROVED_RUN_ID:-}
AUTO_SOURCE_RUN_ID=${AUTO_SOURCE_RUN_ID:-}
SNAPSHOT_PROOF=''
# Keep the manual main-branch and first-attempt guards for database changes.
case "$OP" in
    prepare|cutover|resume-reverse)
        [[ "${GITHUB_ACTIONS:-}" == true &&
           "${GITHUB_EVENT_NAME:-}" == workflow_dispatch &&
           "${GITHUB_REF:-}" == refs/heads/main &&
           "${GITHUB_RUN_ATTEMPT:-}" == 1 ]] || {
            echo 'Use Run workflow on main for a new manual failback operation.' >&2
            exit 1
        }
        ;;
esac
PARAMETER=/soldesk/db/failover-state
NORMAL_PG=default.mysql8.4
fail() { echo "ERROR: $*" >&2; exit 1; }
aws_region() { aws --region "$AWS_REGION" --no-cli-pager "$@"; }
TF_OUTPUT=$(terraform -chdir=infra/aws output -json)
out() { jq -er --arg k "$1" '.[$k].value | select(type == "string" and length > 0)' <<< "$TF_OUTPUT"; }
RDS_ID=$(out rds_instance_id)
RDS_HOST=$(out rds_address)
EC2_ID=$(out mysql_replica_instance_id)
EC2_IP=$(out mysql_replica_private_ip)
EC2_SG=$(out mysql_replica_security_group_id)
RDS_APP=$(out rds_app_secret_arn)
EC2_APP=$(out mysql_replica_app_secret_arn)
RDS_ADMIN=$(out rds_secret_arn)
FORWARD_SECRET=$(out mysql_replication_secret_arn)
REVERSE_SECRET=$(out mysql_reverse_replication_secret_arn)
QUARANTINE=$(out rds_quarantine_security_group_id)
RECOVERY=$(out rds_recovery_security_group_id)
NORMAL_SG=$(jq -er '.security_group_ids.value.rds' <<< "$TF_OUTPUT")
RECOVERY_PG=$(jq -r '.rds_recovery_parameter_group_name.value // empty' <<< "$TF_OUTPUT")
[[ "$(out db_failover_state_parameter_name)" == "$PARAMETER" ]] || fail 'Unexpected route parameter.'
RUN_ID="${GITHUB_RUN_ID:-$(date +%s)}-${GITHUB_RUN_ATTEMPT:-1}"
[[ "$RUN_ID" =~ ^[0-9]+-[0-9]+$ ]] || fail 'Invalid run ID.'
state() { aws_region ssm get-parameter --name "$PARAMETER" --query Parameter.Value --output text; }
expect_state() { jq -e --arg s "$1" --arg a "$2" '.state==$s and .secret_arn==$a' <<< "$(state)" >/dev/null || fail "Expected DB state $1 with correct secret."; }
set_state() {
    local value
    value=$(jq -cn --arg s "$1" --arg a "$2" '{state:$s,secret_arn:$a}')
    aws_region ssm put-parameter --name "$PARAMETER" --type String --overwrite --value "$value" >/dev/null
}
rds_json() { aws_region rds describe-db-instances --db-instance-identifier "$RDS_ID" --query 'DBInstances[0]' --output json; }
sg_is() { jq -e --arg sg "$1" '.VpcSecurityGroups | length==1 and .[0].VpcSecurityGroupId==$sg and .[0].Status=="active"' >/dev/null; }
check_rds() {
    jq -e --arg host "$RDS_HOST" '.Engine=="mysql" and (.EngineVersion|startswith("8.4")) and .Endpoint.Address==$host and .MultiAZ==false and (.PendingModifiedValues|length==0)' <<< "$1" >/dev/null || fail 'Unexpected RDS identity, Multi-AZ or pending modifications.'
}
wait_available() {
    local j i
    for i in $(seq 1 180); do
        j=$(rds_json)
        echo "RDS status: $(jq -r .DBInstanceStatus <<< "$j") ($i/180)"
        if [[ $(jq -r .DBInstanceStatus <<< "$j") == available ]]; then return; fi
        sleep 10
    done
    fail 'RDS availability wait timed out.'
}
wait_config() {
    local sg=$1 pg=$2 sync=$3 j i p
    for i in $(seq 1 120); do
        j=$(rds_json)
        p=$(jq -r '.DBParameterGroups[0].ParameterApplyStatus' <<< "$j")
        echo "RDS configuration: $(jq -r .DBInstanceStatus <<< "$j") / $p ($i/120)"
        if [[ $(jq -r .DBInstanceStatus <<< "$j") == available ]] && sg_is "$sg" <<< "$j" &&
           jq -e --arg pg "$pg" '.DBParameterGroups | length==1 and .[0].DBParameterGroupName==$pg' <<< "$j" >/dev/null &&
           [[ "$p" == in-sync || ( "$sync" == allow-reboot && "$p" == pending-reboot ) ]]; then
            check_rds "$j"; return
        fi
        sleep 5
    done
    fail 'RDS configuration not confirmed.'
}
set_group_ro() {
    local expected=$1
    local result i

    for i in $(seq 1 30); do

        echo "Setting RDS read_only=$expected ($i/30)"

        if result=$(aws_region rds modify-db-parameter-group \
            --db-parameter-group-name "$RECOVERY_PG" \
            --parameters \
            "ParameterName=read_only,ParameterValue=$expected,ApplyMethod=immediate" \
            2>&1); then

            echo "Parameter modification accepted."
            return 0

        fi

        if [[ "$result" == *InvalidDBParameterGroupState* ]]; then

            echo "Parameter group is busy. Retrying in 10 seconds..."
            sleep 10

        else

            echo "$result" >&2
            fail "Failed to modify recovery parameter group."

        fi

    done

    fail "Parameter group modification retry limit exceeded."
}
change_config() {
    local sg=$1 pg=$2 j
    j=$(rds_json); check_rds "$j"
    [[ $(jq -r .DBInstanceStatus <<< "$j") == available ]] || fail 'RDS not available.'
    if ! sg_is "$sg" <<< "$j" || ! jq -e --arg pg "$pg" '.DBParameterGroups | length==1 and .[0].DBParameterGroupName==$pg' <<< "$j" >/dev/null; then
        aws_region rds modify-db-instance --db-instance-identifier "$RDS_ID" \
          --vpc-security-group-ids "$sg" --db-parameter-group-name "$pg" --apply-immediately >/dev/null
    fi
    wait_config "$sg" "$pg" allow-reboot
    j=$(rds_json)
    if [[ $(jq -r '.DBParameterGroups[0].ParameterApplyStatus' <<< "$j") == pending-reboot ]]; then
        echo 'Rebooting isolated RDS to activate parameter group.'
        aws_region rds reboot-db-instance --db-instance-identifier "$RDS_ID" >/dev/null
        aws_region rds wait db-instance-available --db-instance-identifier "$RDS_ID"
    fi
    wait_config "$sg" "$pg" in-sync
}
check_recovery_sg() {
    local j
    j=$(aws_region ec2 describe-security-groups --group-ids "$RECOVERY" --query 'SecurityGroups[0]' --output json)
    # Exact allowlist: only EC2 replica SG on 3306, no public/other groups.
    jq -e --arg sg "$EC2_SG" '
      def valid: length==1 and .[0].IpProtocol=="tcp" and .[0].FromPort==3306 and .[0].ToPort==3306
       and (.[0].IpRanges|length)==0 and (.[0].Ipv6Ranges|length)==0 and (.[0].PrefixListIds|length)==0
       and (.[0].UserIdGroupPairs|length)==1 and .[0].UserIdGroupPairs[0].GroupId==$sg;
      (.IpPermissions|valid) and (.IpPermissionsEgress|valid)' <<< "$j" >/dev/null || fail 'Recovery SG is not isolated as expected.'
}
# Pin the specific manual snapshot to the review, including its creation time.
# Never accept an arbitrary snapshot name from workflow inputs.
verify_snapshot() {
    local review=$1 j resource snapshot fingerprint
    [[ "$review" =~ ^[0-9]+-[0-9]+$ ]] || fail 'Invalid snapshot review ID.'
    SNAPSHOT="sol-failback-review-$review"
    j=$(rds_json)
    check_rds "$j"
    resource=$(jq -er '.DbiResourceId | select(type=="string" and length>0)' <<< "$j") ||
        fail 'Missing RDS resource identity.'
    snapshot=$(aws_region rds describe-db-snapshots --db-snapshot-identifier "$SNAPSHOT" \
        --query 'DBSnapshots[0]' --output json) ||
        fail "Cannot read $SNAPSHOT. Check access or run a new review for a legacy ID."
    fingerprint=$(jq -ce --arg name "$SNAPSHOT" --arg resource "$resource" '
        select(.DBSnapshotIdentifier==$name and .DbiResourceId==$resource
          and .Status=="available" and .SnapshotType=="manual" and .Engine=="mysql"
          and (.DBSnapshotArn | type=="string" and length>0)
          and (.SnapshotCreateTime | type=="string" and length>0))
        | [.DBSnapshotArn, .DbiResourceId, .SnapshotCreateTime]' <<< "$snapshot" |
        sha256sum | cut -d' ' -f1) || fail "Snapshot $SNAPSHOT unavailable or wrong RDS source."
    [[ -z "$SNAPSHOT_PROOF" || "$SNAPSHOT_PROOF" == "$fingerprint" ]] ||
        fail 'Snapshot identity changed during prepare.'
    SNAPSHOT_PROOF=$fingerprint
    echo "Verified review snapshot: $SNAPSHOT"
}
run_remote() {
    local mode=$1 command params id result status i
    command=$(printf '#!/bin/bash\nexport AWS_REGION=%q RDS_HOST=%q REPLICA_IP=%q RDS_SECRET_ARN=%q RDS_APP_SECRET_ARN=%q FORWARD_SECRET=%q REVERSE_SECRET=%q MODE=%q RUN_ID=%q APPROVED_RUN_ID=%q SNAPSHOT_PROOF=%q\n' \
      "$AWS_REGION" "$RDS_HOST" "$EC2_IP" "$RDS_ADMIN" "$RDS_APP" "$FORWARD_SECRET" "$REVERSE_SECRET" "$mode" "$RUN_ID" "$APPROVED_RUN_ID" "$SNAPSHOT_PROOF"; cat db/failback-mysql.sh)
    params=$(jq -cn --arg c "$command" '{commands:[$c],executionTimeout:["1800"]}')
    id=$(aws_region ssm send-command --instance-ids "$EC2_ID" --document-name AWS-RunShellScript \
      --parameters "$params" --timeout-seconds 120 --query Command.CommandId --output text)
    echo "SSM command: $id ($mode)"
    for i in $(seq 1 390); do
        if result=$(aws_region ssm get-command-invocation --command-id "$id" --instance-id "$EC2_ID" --output json 2>&1); then
            status=$(jq -r .Status <<< "$result")
            case "$status" in
                Success)
                    jq -r .StandardOutputContent <<< "$result"
                    jq -e '.ResponseCode==0' <<< "$result" >/dev/null || fail 'Remote command returned error.'
                    if [[ "$mode" == status && -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
                        jq -r '.StandardOutputContent | split("\n")[] |
                          select(test("^MySQL patches: EC2=(8[.]4[.][0-9]+|unknown) RDS=(8[.]4[.][0-9]+|unknown)$")
                            or .=="Failback blocked: verify MySQL patches before review."
                            or test("^(Review ID|Seed run ID): [0-9]+-[0-9]+$")) | "- " + .' \
                            <<< "$result" >> "$GITHUB_STEP_SUMMARY"
                    fi
                    return ;;
                Pending|InProgress|Delayed|Cancelling) ;;
                *)
                    if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
                        printf '### Failed SSM stage — %s\n' "$mode" >> "$GITHUB_STEP_SUMMARY"
                        if [[ "$result" =~ Patch\ version\ mismatch:\ EC2=(8\.4\.[0-9]+)\ RDS=(8\.4\.[0-9]+) ]]; then
                            printf 'MySQL patch mismatch. EC2 %s, RDS %s. Keep EC2 primary and align versions before a new review.\n' \
                                "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" >> "$GITHUB_STEP_SUMMARY"
                        fi
                    fi
                    jq -r '.StandardOutputContent,.StandardErrorContent' <<< "$result" >&2
                    fail "Remote $mode failed ($status)." ;;
            esac
        elif [[ "$result" != *InvocationDoesNotExist* ]]; then
            fail 'Cannot retrieve SSM result; inspect command before retry.'
        fi
        if (( i % 6 == 0 )); then echo "Waiting for $mode ($i/390)"; fi
        sleep 5
    done
    fail 'SSM wait timed out; remote execution may still be active.'
}
# Guard the temporary write window, including explicit fail/exit and SSM errors.
# Never change the app route, expose the RDS SG or clear a seed marker on error.
restore_read_only_on_exit() {
    local rc=$? cleanup_rc
    trap - ERR EXIT INT TERM
    set +e
    echo 'Prepare interrupted. Checking isolation before restoring RDS read_only=1.' >&2
    (
        set -e
        expect_state EC2_PRIMARY "$EC2_APP"
        j=$(rds_json)
        sg_is "$RECOVERY" <<< "$j" || fail 'RDS isolation changed.'
        jq -e --arg pg "$RECOVERY_PG" \
          '.DBParameterGroups[0].DBParameterGroupName==$pg' <<< "$j" >/dev/null || fail 'RDS parameter group changed.'
        set_group_ro 1
        wait_config "$RECOVERY" "$RECOVERY_PG" in-sync
        run_remote confirm-ro
    )
    cleanup_rc=$?
    if (( cleanup_rc != 0 )); then
        echo 'CRITICAL: RDS read-only state UNCONFIRMED. Keep isolation and check RDS/SSM immediately.' >&2
    fi
    echo 'Inspect status and the last SSM command before any recovery. Do not delete markers.' >&2
    exit "$rc"
}
trap 'echo "Failback interrupted. Do not rerun blindly; inspect state, RDS, EC2 and SSM command." >&2' ERR

case "$OP" in
status)
    route=$(state | jq -ce --arg rds "$RDS_APP" --arg ec2 "$EC2_APP" '
      {state,failover_run_id,route:(if .secret_arn==$rds then "RDS" elif .secret_arn==$ec2 then "EC2" else "UNKNOWN" end)}')
    echo "$route"
    if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
        jq -r 'select(.state | test("^[A-Z0-9_]+$")) | "### DB status\n- State: \(.state)\n- Route: \(.route)"' \
            <<< "$route" >> "$GITHUB_STEP_SUMMARY"
    fi
    j=$(rds_json)
    jq '{DBInstanceStatus,EngineVersion,MultiAZ,PendingModifiedValues,VpcSecurityGroups,DBParameterGroups}' <<< "$j"
    if [[ $(jq -r .DBInstanceStatus <<< "$j") == available ]] && { sg_is "$RECOVERY" <<< "$j" || sg_is "$NORMAL_SG" <<< "$j"; }; then
        run_remote status
    else
        run_remote local-status
    fi
    ;;
verify-review)
    [[ "$REVIEWED" != true && "$APPROVED_RUN_ID" =~ ^[0-9]+-[0-9]+$ ]] || fail 'Provide the review ID without replacement authorization.'
    expect_state EC2_PRIMARY "$EC2_APP"
    [[ -n "$RECOVERY_PG" ]] || fail 'Missing recovery parameter group.'
    check_recovery_sg
    wait_config "$RECOVERY" "$RECOVERY_PG" in-sync
    verify_snapshot "$APPROVED_RUN_ID"
    run_remote review-check
    echo 'Read-only preflight passed. EC2 remains primary. This does not authorize prepare.'
    ;;
review|prepare)
    if [[ "$OP" == prepare ]]; then
        [[ "$CONFIRM" == PREPARE && "$REVIEWED" == true &&
           "$APPROVED_RUN_ID" =~ ^[0-9]+-[0-9]+$ ]] || fail 'Type PREPARE, provide the review ID and confirm RDS data reconciliation.'
    else
        [[ "$REVIEWED" != true ]] || fail 'Review must not authorize replacement.'
    fi
    expect_state EC2_PRIMARY "$EC2_APP"
    if [[ -n "$AUTO_SOURCE_RUN_ID" ]]; then
        [[ "$OP" == review && "$AUTO_SOURCE_RUN_ID" =~ ^[0-9]+-[0-9]+$ ]] || fail 'Invalid automatic recovery source.'
        jq -e --arg run "$AUTO_SOURCE_RUN_ID" '.failover_run_id == $run' <<< "$(state)" >/dev/null ||
            fail 'Stale failover event or no matching successful promotion.'
    fi
    [[ -n "$RECOVERY_PG" ]] || fail 'Recovery parameter group missing in Terraform outputs.'
    bash db/auto-failover-control.sh disarm
    check_recovery_sg
    run_remote guard
    j=$(rds_json); check_rds "$j"
    if [[ "$REVIEWED" == true ]]; then
        sg_is "$RECOVERY" <<< "$j" || fail 'Run review first. RDS must have the recovery SG.'
        jq -e --arg pg "$RECOVERY_PG" '.DBInstanceStatus=="available" and .DBParameterGroups[0].DBParameterGroupName==$pg and .DBParameterGroups[0].ParameterApplyStatus=="in-sync"' <<< "$j" >/dev/null || fail 'Run review first and reconcile old RDS before running prepare.'
    fi
    if [[ $(jq -r .DBInstanceStatus <<< "$j") == stopped ]]; then
        sg_is "$QUARANTINE" <<< "$j" || fail 'Stopped RDS not quarantined.'
        aws_region rds start-db-instance --db-instance-identifier "$RDS_ID" >/dev/null
        wait_available
    fi
    j=$(rds_json); check_rds "$j"
    sg_is "$QUARANTINE" <<< "$j" || sg_is "$RECOVERY" <<< "$j" || fail 'RDS not isolated.'
    [[ $(jq -r .DBInstanceStatus <<< "$j") == available ]] || fail 'RDS not available.'
    # Review phase stays read-only; EC2 remains the only writer.
    # Configure RDS during review.
    # Prepare must reuse the reviewed RDS configuration.
    if [[ "$OP" == review ]]; then
        set_group_ro 1
        change_config "$RECOVERY" "$RECOVERY_PG"
    else
        echo "Reusing reviewed RDS configuration."
        wait_config "$RECOVERY" "$RECOVERY_PG" in-sync
    fi

    if [[ "$OP" == review ]]; then
        # Snapshot activity may rotate logs and generate database events.
        # Compare business data across that window, then start a NEW review.
        expect_state EC2_PRIMARY "$EC2_APP"
        check_recovery_sg
        run_remote snapshot-check
        SNAPSHOT="sol-failback-review-$RUN_ID"
        echo "Creating isolated RDS snapshot before recording review: $SNAPSHOT"
        aws_region rds create-db-snapshot --db-instance-identifier "$RDS_ID" --db-snapshot-identifier "$SNAPSHOT" >/dev/null
        aws_region rds wait db-snapshot-available --db-snapshot-identifier "$SNAPSHOT"
        wait_config "$RECOVERY" "$RECOVERY_PG" in-sync
        expect_state EC2_PRIMARY "$EC2_APP"
        check_recovery_sg
        verify_snapshot "$RUN_ID"
        run_remote review
        echo "Review ID: $RUN_ID"
        echo 'REVIEW REQUIRED: reconcile any old-RDS-only transactions before replacement.'
        echo 'EC2 remains primary. No data was replaced.'
        if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
            printf '### RDS recovery review ready\n- Review ID: %s\n- Snapshot: %s\n- Run verify-review with this ID. Reconcile old RDS data before running prepare.\n' "$RUN_ID" "$SNAPSHOT" >> "$GITHUB_STEP_SUMMARY"
        fi
        exit 0
    fi
    verify_snapshot "$APPROVED_RUN_ID"
    run_remote review-check
    wait_config "$RECOVERY" "$RECOVERY_PG" in-sync
    expect_state EC2_PRIMARY "$EC2_APP"
    # Stage both logical backups while RDS is still fenced.
    check_recovery_sg
    run_remote backup
    verify_snapshot "$APPROVED_RUN_ID"
    expect_state EC2_PRIMARY "$EC2_APP"
    check_recovery_sg
    wait_config "$RECOVERY" "$RECOVERY_PG" in-sync
    trap restore_read_only_on_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    set_group_ro 0
    wait_config "$RECOVERY" "$RECOVERY_PG" in-sync
    verify_snapshot "$APPROVED_RUN_ID"
    expect_state EC2_PRIMARY "$EC2_APP"
    check_recovery_sg
    run_remote seed
    set_group_ro 1
    wait_config "$RECOVERY" "$RECOVERY_PG" in-sync
    run_remote confirm-ro
    trap - EXIT INT TERM
    expect_state EC2_PRIMARY "$EC2_APP"
    run_remote reverse-start
    echo 'Reverse CDC ready. EC2_PRIMARY remains active.'
    echo "Seed run ID: $RUN_ID"
    if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
        printf '### Reverse CDC ready\n- Seed run ID: %s\n- EC2 remains primary. Check status, then run cutover with this seed run ID.\n- Backup snapshot: %s\n' "$RUN_ID" "$SNAPSHOT" >> "$GITHUB_STEP_SUMMARY"
    fi
    ;;
cutover)
    [[ "$CONFIRM" == FAILBACK && "$APPROVED_RUN_ID" =~ ^[0-9]+-[0-9]+$ ]] || fail 'Type FAILBACK and supply the current seed run ID.'
    expect_state EC2_PRIMARY "$EC2_APP"
    [[ -n "$RECOVERY_PG" ]] || fail 'Missing recovery parameter group.'
    check_recovery_sg
    wait_config "$RECOVERY" "$RECOVERY_PG" in-sync
    run_remote cutover-check
    bash db/auto-failover-control.sh disarm
    expect_state EC2_PRIMARY "$EC2_APP"
    check_recovery_sg
    wait_config "$RECOVERY" "$RECOVERY_PG" in-sync
    set_state FAILING_BACK "$EC2_APP"
    # Application cache TTL is 5s; the DB fence also blocks cached/in-flight writers.
    sleep 7
    run_remote fence-and-drain
    # Both databases fenced from application writes until final publication.
    expect_state FAILING_BACK "$EC2_APP"
    change_config "$RECOVERY" "$NORMAL_PG"
    run_remote forward-start
    # Open only the original normal SG after EC2 is read-only and forward CDC is healthy.
    change_config "$NORMAL_SG" "$NORMAL_PG"
    run_remote finalize
    expect_state FAILING_BACK "$EC2_APP"
    set_state NORMAL "$RDS_APP"
    echo 'Failback complete: NORMAL. Verify WAS and a new reservation.'
    ;;
resume-reverse)
    [[ "$CONFIRM" =~ ^[0-9]+-[0-9]+$ ]] ||
        fail 'Enter the original seed run ID.'
    expect_state EC2_PRIMARY "$EC2_APP"
    [[ -n "$RECOVERY_PG" ]] ||
        fail 'Missing recovery parameter group.'
    check_recovery_sg
    wait_config "$RECOVERY" "$RECOVERY_PG" in-sync
    bash db/auto-failover-control.sh disarm
    # 기존 seed 실행 ID 재사용
    RUN_ID="$CONFIRM"
    echo "Resuming reverse CDC from seed run: $RUN_ID"
    set_group_ro 1
    wait_config "$RECOVERY" "$RECOVERY_PG" in-sync
    expect_state EC2_PRIMARY "$EC2_APP"
    run_remote reverse-start
    echo 'Reverse CDC ready. EC2_PRIMARY remains active.'
    ;;
*) fail 'Expected review, verify-review, prepare, status, resume-reverse or cutover.' ;;
esac
