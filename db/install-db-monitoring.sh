#!/bin/bash
# Run from repository root with initialized Terraform backend and AWS credentials.
set -euo pipefail
AWS_REGION=${AWS_REGION:-ap-northeast-2}
TF_OUTPUT=$(terraform -chdir=infra/aws output -json)
out() { jq -er --arg key "$1" '.[$key].value | select(type == "string" and length > 0)' <<< "$TF_OUTPUT"; }
ID=$(jq -r '.mysql_replica_instance_id.value // empty' <<< "$TF_OUTPUT")
if [[ -z "$ID" ]]; then echo 'Replica disabled; skip DB monitoring.'; exit 0; fi
RDS_ID=$(out rds_instance_id)
RDS_HOST=$(out rds_address)
RDS_SECRET_ARN=$(out rds_secret_arn)
TABLE=$(jq -r '.db_auto_failover_table.value // empty' <<< "$TF_OUTPUT")
if [[ -n "$TABLE" ]]; then
    NORMAL_SG=$(jq -er '.security_group_ids.value.rds' <<< "$TF_OUTPUT")
    QUARANTINE_SG=$(out rds_quarantine_security_group_id)
    [[ "$NORMAL_SG" =~ ^sg-[0-9a-f]+$ && "$QUARANTINE_SG" =~ ^sg-[0-9a-f]+$ &&
       "$NORMAL_SG" != "$QUARANTINE_SG" ]] || {
        echo 'Expected distinct RDS normal and quarantine security groups.' >&2
        exit 1
    }
fi
# Values are identifiers/ARNs only. No secret values are transmitted to SSM.
REMOTE=$(cat <<'REMOTE_HEADER'
#!/bin/bash
set -euo pipefail
umask 077
install -d -m 0700 /opt/sol-mysql/monitoring
cd /opt/sol-mysql/monitoring
stage=$(mktemp -d .install.XXXXXX)
trap 'rm -rf "$stage"' EXIT
cat > "$stage/collect-db-metrics.py" <<'COLLECTOR_PY'
REMOTE_HEADER
collector=$(cat db/collect-db-metrics.py)
printf '%s\nCOLLECTOR_PY\n' "$collector"
cat <<'REMOTE_ENV'
cat > "$stage/collector.env" <<'COLLECTOR_ENV'
REMOTE_ENV
printf 'AWS_REGION=%s\nRDS_ID=%s\nRDS_HOST=%s\nRDS_SECRET_ARN=%s\n' "$AWS_REGION" "$RDS_ID" "$RDS_HOST" "$RDS_SECRET_ARN"
# Avoid a new per-instance metric series when the optional stack is disabled.
if [[ -n "$TABLE" ]]; then
    printf 'REPLICA_ID=%s\nRDS_NORMAL_SG=%s\nRDS_QUARANTINE_SG=%s\n' "$ID" "$NORMAL_SG" "$QUARANTINE_SG"
fi
cat <<'REMOTE_FOOTER'
COLLECTOR_ENV
chmod 600 "$stage/collector.env"
chmod 700 "$stage/collect-db-metrics.py"
python3 -m py_compile "$stage/collect-db-metrics.py"
mv "$stage/collector.env" collector.env
mv "$stage/collect-db-metrics.py" collect-db-metrics.py
cat > /etc/systemd/system/sol-db-monitor.service <<'UNIT'
[Unit]
Description=SOL-Dining DB Metrics Collector
After=network-online.target docker.service
Wants=network-online.target
[Service]
Type=oneshot
EnvironmentFile=/opt/sol-mysql/monitoring/collector.env
Environment=AWS_MAX_ATTEMPTS=1
Environment=AWS_PAGER=
ExecStart=/usr/bin/python3 /opt/sol-mysql/monitoring/collect-db-metrics.py
TimeoutStartSec=150
UNIT
cat > /etc/systemd/system/sol-db-monitor.timer <<'UNIT'
[Unit]
Description=Collect DB metrics once per minute
[Timer]
OnCalendar=*-*-* *:*:00
AccuracySec=1s
Unit=sol-db-monitor.service
[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable sol-db-monitor.timer
systemctl restart sol-db-monitor.timer
systemctl start sol-db-monitor.service
sha256sum collect-db-metrics.py
systemctl list-timers sol-db-monitor.timer --no-pager
REMOTE_FOOTER
)
PARAMS=$(jq -cn --arg c "$REMOTE" '{commands:[$c],executionTimeout:["240"]}')
awsr() { aws --region "$AWS_REGION" --no-cli-pager "$@"; }
CMD=$(awsr ssm send-command --instance-ids "$ID" --document-name AWS-RunShellScript --parameters "$PARAMS" --timeout-seconds 120 --query Command.CommandId --output text)
echo "SSM command: $CMD"
for _ in $(seq 1 80); do
  if RESULT=$(awsr ssm get-command-invocation --command-id "$CMD" --instance-id "$ID" --output json 2>&1); then
    STATUS=$(jq -r .Status <<< "$RESULT")
    case "$STATUS" in
      Success) jq -r '.StandardOutputContent' <<< "$RESULT"; exit 0 ;;
      Pending|InProgress|Delayed|Cancelling) ;;
      *) jq -r '.StandardOutputContent,.StandardErrorContent' <<< "$RESULT" >&2; exit 1 ;;
    esac
  elif [[ "$RESULT" != *InvocationDoesNotExist* ]]; then
    echo 'Could not read SSM invocation status.' >&2; exit 1
  fi
  sleep 5
done
echo 'SSM command did not finish in time; inspect actual invocation.' >&2
exit 1
