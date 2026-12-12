#!/bin/bash
# Invoked only inside the shared terraform-aws concurrency group.
set -euo pipefail
umask 077
AWS_REGION=${AWS_REGION:-ap-northeast-2}
awsr() { aws --region "$AWS_REGION" --no-cli-pager "$@"; }
TF_OUTPUT=$(terraform -chdir=infra/aws output -json)
TABLE=$(jq -r '.db_auto_failover_table.value // empty' <<< "$TF_OUTPUT")
KEY='{"id":{"S":"control"}}'
OP=${1:?expected arm, disarm, or claim}
fail() { echo "ERROR: $*" >&2; exit 1; }
opted_in() {
    [[ "${AUTO_FAILOVER_ENABLED:-false}" == true &&
       "${AUTO_FAILOVER_ACCEPT_DATA_LOSS:-false}" == true ]]
}
if [[ -z "$TABLE" ]]; then
    [[ "$OP" != claim ]] || fail 'No automatic failover control table.'
    if [[ "$OP" == arm ]] && opted_in &&
       [[ -n "$(jq -r '.mysql_replica_instance_id.value // empty' <<< "$TF_OUTPUT")" ]]; then
        fail 'Automation enabled but Terraform resources are missing.'
    fi
    echo 'Auto failover resources absent; skip.'
    exit 0
fi

case "$OP" in
    disarm)
        # Deleting the control item also invalidates any queued dispatch.
        awsr dynamodb delete-item --table-name "$TABLE" --key "$KEY" >/dev/null
        echo 'Auto failover disarmed.'
        ;;
    arm)
        # Never preserve an old armed generation on a failed initialization.
        awsr dynamodb delete-item --table-name "$TABLE" --key "$KEY" >/dev/null
        if ! opted_in; then
            echo 'Automatic data-loss risk not explicitly accepted; stay disarmed.'
            exit 0
        fi
        bash db/check-failover-state.sh
        REPLICA=$(jq -er '.mysql_replica_instance_id.value | select(type=="string" and length>0)' <<< "$TF_OUTPUT")
        SECRET=$(jq -er '.db_auto_failover_token_secret_arn.value | select(type=="string" and length>0)' <<< "$TF_OUTPUT")
        [[ -n "${DB_AUTO_FAILOVER_GITHUB_TOKEN:-}" ]] || fail 'GitHub dispatch credential missing.'
        # Do not send the token in command-line arguments or Terraform state.
        TMP=$(mktemp)
        trap 'rm -f "$TMP"' EXIT
        printf '%s' "$DB_AUTO_FAILOVER_GITHUB_TOKEN" > "$TMP"
        unset DB_AUTO_FAILOVER_GITHUB_TOKEN
        awsr secretsmanager put-secret-value --secret-id "$SECRET" --secret-string "file://$TMP" >/dev/null
        rm -f "$TMP"
        trap - EXIT
        GENERATION=$(python3 -c 'import uuid; print(uuid.uuid4())')
        NOW=$(date +%s)
        # Exclude the partial minute at the end of infrastructure initialization.
        AFTER=$(( (NOW / 60 + 1) * 60 ))
        ITEM=$(jq -cn --arg g "$GENERATION" --arg r "$REPLICA" --arg a "$AFTER" \
            '{id:{S:"control"},status:{S:"ARMED"},generation:{S:$g},replica_id:{S:$r},armed_after:{N:$a}}')
        awsr dynamodb put-item --table-name "$TABLE" --item "$ITEM" >/dev/null
        echo 'Auto failover armed; Lambda must observe two healthy samples before READY.'
        ;;
    claim)
        opted_in || fail 'Automatic failover not explicitly enabled/accepted.'
        [[ "${AUTO_DISPATCH_ID:-}" =~ ^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$ ]] || fail 'Invalid automatic dispatch ID.'
        REPLICA=$(jq -er '.mysql_replica_instance_id.value | select(type=="string" and length>0)' <<< "$TF_OUTPUT")
        NOW=$(date +%s)
        VALUES=$(jq -cn --arg d "$AUTO_DISPATCH_ID" --arg r "$REPLICA" --arg n "$NOW" \
            '{":d":{S:$d},":r":{S:$r},":n":{N:$n},":old":{S:"DISPATCHED"},":new":{S:"RUNNING"}}')
        # Atomic, one-time and bound to the current replica. Reruns/expired jobs fail.
        awsr dynamodb update-item --table-name "$TABLE" --key "$KEY" \
            --update-expression 'SET #s = :new' \
            --condition-expression '#s = :old AND dispatch_id = :d AND replica_id = :r AND expires_at >= :n' \
            --expression-attribute-names '{"#s":"status"}' \
            --expression-attribute-values "$VALUES" >/dev/null
        echo 'Automatic failover dispatch claimed. Rechecking live replica and RDS.'
        ;;
    *) fail "Unknown control operation: $OP" ;;
esac
