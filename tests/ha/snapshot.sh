#!/bin/bash
# Read-only snapshots of a dedicated Cognito test user's seven-day reservation range.
# Run from repo root, only while this user's writes are paused.
set -euo pipefail
umask 077
TARGET=${1:?ec2 or rds}; MEMBER=${2:?Cognito sub}; DAY=${3:?YYYY-MM-DD}
[[ "$TARGET" == ec2 || "$TARGET" == rds ]]
[[ "$MEMBER" =~ ^[a-fA-F0-9-]{36}$ && "$DAY" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]
export AWS_REGION=${AWS_REGION:-ap-northeast-2}
TF=$(terraform -chdir=infra/aws output -json)
out() { jq -er --arg k "$1" '.[$k].value | select(type=="string" and length>0)' <<< "$TF"; }
INSTANCE=$(out mysql_replica_instance_id)
HOST=$(out rds_address)
ARN=$(out rds_secret_arn)
awsr() { aws --region "$AWS_REGION" --no-cli-pager "$@"; }
LAST=0
TMP=$(mktemp); trap 'rm -f "$TMP"' EXIT
printf 'id\trestaurant_id\tmenu_id\tvisit_date\tvisit_time\tguests\tunit_price\tstatus\n' > "$TMP"
while :; do
    SQL="SELECT id,restaurant_id,menu_id,DATE_FORMAT(visit_date,'%Y-%m-%d'),TIME_FORMAT(visit_time,'%H:%i'),guests,unit_price,status FROM soldining.reservations WHERE member_sub='$MEMBER' AND visit_date >= '$DAY' AND visit_date < DATE_ADD('$DAY', INTERVAL 7 DAY) AND id > $LAST ORDER BY id LIMIT 100;"
    COMMAND=$(
        printf '#!/bin/bash\nset -euo pipefail\numask 077\n'
        printf 'export AWS_REGION=%q TARGET=%q HOST=%q ARN=%q SQL=%q\n' "$AWS_REGION" "$TARGET" "$HOST" "$ARN" "$SQL"
        cat <<'REMOTE'
C=sol-mysql-replica
if [[ "$TARGET" == ec2 ]]; then
    docker exec "$C" mysql --defaults-extra-file=/run/secrets/mysql-client.cnf -N -B -e "$SQL"
else
    # Use the instance role, temporary file and existing RDS CA; no credentials in SSM parameters.
    aws secretsmanager get-secret-value --region "$AWS_REGION" --secret-id "$ARN" --query SecretString --output text --no-cli-pager |
      python3 -c 'import json,sys; s=json.load(sys.stdin); print("[client]\nuser="+json.dumps(s["username"])+"\npassword="+json.dumps(s["password"]))' |
      docker exec -i "$C" sh -c 'set -eu; umask 077; f=$(mktemp); trap '\''rm -f "$f"'\'' EXIT; cat > "$f"; mysql --defaults-extra-file="$f" --host="$1" --port=3306 --protocol=TCP --ssl-mode=VERIFY_IDENTITY --ssl-ca=/etc/sol-tls/rds-global-bundle.pem --connect-timeout=5 -N -B -e "$2"' ha-snapshot "$HOST" "$SQL"
fi
printf '__HA_END__\n'
REMOTE
    )
    PARAMS=$(jq -cn --arg c "$COMMAND" '{commands:[$c],executionTimeout:["90"]}')
    ID=$(awsr ssm send-command --instance-ids "$INSTANCE" --document-name AWS-RunShellScript --parameters "$PARAMS" --timeout-seconds 120 --query Command.CommandId --output text)
    if ! awsr ssm wait command-executed --command-id "$ID" --instance-id "$INSTANCE"; then
        echo "Snapshot command failed/timed out: $ID" >&2; exit 1
    fi
    J=$(awsr ssm get-command-invocation --command-id "$ID" --instance-id "$INSTANCE" --output json)
    jq -e '.Status=="Success" and .ResponseCode==0' <<< "$J" >/dev/null
    RAW=$(jq -r .StandardOutputContent <<< "$J")
    [[ "$(tail -n 1 <<< "$RAW")" == __HA_END__ ]] || { echo 'Truncated snapshot; stop' >&2; exit 1; }
    PAGE=$(sed '$d' <<< "$RAW")
    [[ -n "$PAGE" ]] || break
    awk -F '\t' -v last="$LAST" 'NF!=8 || $1 !~ /^[0-9]+$/ || $1+0 <= last+0 {exit 1} {last=$1} END {if(NR>100) exit 1}' <<< "$PAGE"
    printf '%s\n' "$PAGE" >> "$TMP"
    LAST=$(tail -n 1 <<< "$PAGE" | cut -f1)
    [[ $(wc -l <<< "$PAGE") -eq 100 ]] || break
done
cat "$TMP"
