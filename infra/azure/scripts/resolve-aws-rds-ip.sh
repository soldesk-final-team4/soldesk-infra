#!/usr/bin/env bash
# stdout: one verified private IPv4, or empty only for an explicit first-build absence.
set -euo pipefail
mode="${1:?use allow-absent or required}"
case "$mode" in allow-absent|required) ;; *) exit 2;; esac
: "${AWS_REGION:?AWS_REGION required}"
: "${AWS_ACCOUNT_ID:?AWS_ACCOUNT_ID required}"
[[ "$(aws sts get-caller-identity --query Account --output text)" == "$AWS_ACCOUNT_ID" ]] || {
  echo 'ERROR: Unexpected AWS account' >&2; exit 1;
}
# API/permission failures are not interpreted as absence.
dbs=$(aws rds describe-db-instances \
  --region "$AWS_REGION" \
  --filters Name=db-instance-id,Values=sol-rds-mysql \
  --query "DBInstances[?DBInstanceIdentifier=='sol-rds-mysql'].{status:DBInstanceStatus,host:Endpoint.Address,port:Endpoint.Port}" \
  --output json)
jq -e 'type == "array"' <<< "$dbs" >/dev/null
if [[ "$(jq -er 'length' <<< "$dbs")" == 0 ]]; then
  if [[ "$mode" == allow-absent ]]; then
    echo 'AWS RDS does not exist yet; defer cross-cloud route resources.' >&2
    exit 0
  fi
  echo 'ERROR: AWS RDS must exist for route synchronization.' >&2; exit 1
fi
host=$(jq -er 'if length == 1 and .[0].status == "available" and .[0].port == 3306 then .[0].host | select(type == "string" and endswith(".rds.amazonaws.com")) else error("RDS not available or ambiguous") end' <<< "$dbs")
# RDS endpoint is the configured source; never automatically point the DR path
# at a former RDS writer during EC2_PRIMARY / failback.
state=$(aws ssm get-parameter --region "$AWS_REGION" \
  --name /soldesk/db/failover-state --query Parameter.Value --output text)
jq -e '.state == "NORMAL"' <<< "$state" >/dev/null || {
  echo 'ERROR: DB failover state is not NORMAL; route synchronization blocked.' >&2; exit 1;
}
for i in $(seq 1 12); do
  if result=$(getent ahostsv4 "$host" | awk '{print $1}' | sort -u); then
    if ip=$(python3 - "$result" <<'PY'
import ipaddress, sys
try:
    ips = {ipaddress.IPv4Address(p) for p in sys.argv[1].split()}
    if len(ips) != 1:
        raise ValueError()
    ip = ips.pop()
    if not any(ip in ipaddress.IPv4Network(cidr) for cidr in ("10.10.21.0/24", "10.10.22.0/24")):
        raise ValueError()
    print(ip)
except ValueError:
    sys.exit(1)
PY
    ); then
      printf '%s\n' "$ip"
      exit 0
    fi
  fi
  (( i == 12 )) || sleep 5
done
echo 'ERROR: RDS endpoint did not resolve to exactly one SOL private DB IPv4.' >&2
exit 1
