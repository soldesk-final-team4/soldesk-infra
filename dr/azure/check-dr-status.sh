#!/usr/bin/env bash
# Non-mutating deployment diagnostics. Run from a signed-in AWS/Azure CLI.
# Azure Run Command executes only the companion read-only inspection.
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export AWS_REGION="${AWS_REGION:-ap-northeast-2}"
export AWS_DEFAULT_REGION="${AWS_DEFAULT_REGION:-$AWS_REGION}"
SUB="${AZURE_SUBSCRIPTION_ID:-06163644-fc25-4087-9e04-29dcb55e1d92}"
RG=soldesk-rg
ZONE=Z021108911LKYR6GOH71L
GATEWAY=SOL-DR-app-gw
VM=SOL-DR-app-vm
bad=0
aws_ok=0
azure_ok=0
DNS=''
IP=''
run() {
  "$@" || { echo "CHECK_FAILED: $1 (see preceding error)" >&2; bad=1; }
}
echo "=== AWS identity ==="
if account=$(aws sts get-caller-identity --query Account --output text) &&
    [[ "$account" == 350353785437 ]]; then
  echo "$account"; aws_ok=1
else
  echo 'AWS authentication failed or unexpected account'; bad=1
fi
echo "=== Azure subscription ==="
if az account show --subscription "$SUB" --query id -o tsv >/dev/null; then
  echo "$SUB"; azure_ok=1
else
  echo 'Azure authentication failed'; bad=1
fi
if (( aws_ok )); then
  echo "=== AWS RDS source ==="
  run aws rds describe-db-instances --db-instance-identifier sol-rds-mysql \
    --query 'DBInstances[0].{Status:DBInstanceStatus,Endpoint:Endpoint.Address,Port:Endpoint.Port,Engine:EngineVersion}' --output json
  if RDS_HOST=$(aws rds describe-db-instances --db-instance-identifier sol-rds-mysql \
    --query 'DBInstances[0].Endpoint.Address' --output text); then
    echo "RDS endpoint DNS IPv4 (runner view; compare to Azure UDR /32):"
    getent ahostsv4 "$RDS_HOST" | awk '{print $1}' | sort -u || true
  fi
  if state=$(aws ssm get-parameter --name /soldesk/db/failover-state --query Parameter.Value --output text); then
    jq '{state,writer}' <<< "$state" || bad=1
  else
    bad=1
  fi
  echo "=== Route53 apex and health records ==="
  if DNS=$(aws route53 list-resource-record-sets --hosted-zone-id "$ZONE" \
    --query "ResourceRecordSets[?Type=='A' && (Name=='soldeskdj.store.' || Name=='aws-health.soldeskdj.store.' || Name=='azure-health.soldeskdj.store.')]" --output json); then
    jq . <<< "$DNS" || bad=1
    for role in PRIMARY SECONDARY; do
      host=aws-health.soldeskdj.store; path=/api/ready
      if [[ $role == SECONDARY ]]; then host=azure-health.soldeskdj.store; path=/api/dr-ready; fi
      if ! id=$(jq -er --arg role "$role" '
        [.[] | select(.Name=="soldeskdj.store." and .Failover==$role and
          ($role=="SECONDARY" or (.AliasTarget.EvaluateTargetHealth==true and
           .AliasTarget.DNSName=="aws-health.soldeskdj.store.")))] |
        if length==1 then .[0].HealthCheckId // empty else empty end' <<< "$DNS"); then
        echo "Missing or invalid $role failover record"; bad=1; continue
      fi
      echo "=== Health check $id ==="
      if ! aws route53 get-health-check --health-check-id "$id" --output json |
        jq -e --arg host "$host" --arg path "$path" '.HealthCheck.HealthCheckConfig |
          .FullyQualifiedDomainName==$host and .ResourcePath==$path and .Type=="HTTPS"
          and .Port==443 and .EnableSNI and (.Inverted|not) and (.Disabled|not)' >/dev/null; then
        echo "Incorrect $role HTTPS health check"; bad=1
      fi
      run aws route53 get-health-check-status --health-check-id "$id" \
        --query 'HealthCheckObservations[].StatusReport.Status' --output json
    done
  else
    bad=1
  fi
fi
if (( azure_ok )); then
  echo "=== Azure Gateway Public IP ==="
  IP=$(az network public-ip show --subscription "$SUB" -g "$RG" -n SOL-DR-gw-pip --query ipAddress -o tsv) || bad=1
  echo "${IP:-UNAVAILABLE}"
  if [[ -n "$IP" ]] && [[ -n "$DNS" ]]; then
    echo "=== DNS current IP comparison ==="
    if jq -e --arg ip "$IP" '
      ([.[] | select(.Name=="soldeskdj.store." and .Failover=="SECONDARY") |
        .ResourceRecords[]?.Value] == [$ip]) and
      ([.[] | select(.Name=="azure-health.soldeskdj.store.") |
        .ResourceRecords[]?.Value] == [$ip])
    ' <<< "$DNS" >/dev/null; then
      echo 'Azure Gateway IP matches both Route53 records'
    else
      echo 'DNS_IP_MISMATCH: existing Azure DNS differs from current Gateway'; bad=1
    fi
  fi
  echo "=== Gateway backend health ==="
  run az network application-gateway show-backend-health --subscription "$SUB" -g "$RG" -n "$GATEWAY" \
    --query 'backendAddressPools[].backendHttpSettingsCollection[].servers[].{address:address,health:health,detail:healthProbeLog}' -o json
  echo "=== Azure MySQL server ==="
  run az mysql flexible-server list --subscription "$SUB" -g "$RG" \
    --query '[].{Name:name,State:state,FQDN:fullyQualifiedDomainName}' -o table
  echo "=== Azure DB source route ==="
  run az network route-table route list --subscription "$SUB" -g "$RG" --route-table-name SOL-db-dr-rt \
    --query '[].{Name:name,Prefix:addressPrefix,NextHop:nextHopIpAddress}' -o table
  echo "=== Azure VM internal status ==="
  if VM_REPORT=$(az vm run-command invoke --subscription "$SUB" -g "$RG" -n "$VM" \
    --command-id RunShellScript --scripts @"$DIR/check-dr-vm.sh" \
    --query 'value[].message' -o tsv); then
    printf '%s\n' "$VM_REPORT"
    if ! grep -qx 'LOCAL_ROUTING_CHECK=OK' <<< "$VM_REPORT"; then
      echo 'Azure local DB routing not verified; check routing service.'; bad=1
    fi
    if ! grep -qx 'DB_READ_CHECK=OK' <<< "$VM_REPORT" ||
       ! grep -qx 'REPLICATION_CHECK=OK' <<< "$VM_REPORT"; then
      echo 'DB/replication readiness not verified; check replica status with authorized admin.'
      bad=1
    fi
  else
    bad=1
  fi
fi
probe() {
  local host="$1" path="$2" code
  shift 2
  code=$(curl -sS --max-time 15 -o /dev/null -w '%{http_code}' "$@" "https://$host$path") || code=000
  printf '%s%s -> HTTP %s\n' "$host" "$path" "$code"
  [[ "$code" == 200 ]] || bad=1
}
echo "=== Public HTTPS via DNS ==="
for host in aws-health.soldeskdj.store azure-health.soldeskdj.store; do
  ready=/api/ready
  if [[ "$host" == azure-health.* ]]; then ready=/api/dr-ready; fi
  for path in /api/health "$ready" /api/restaurants; do probe "$host" "$path"; done
done
if [[ -n "$IP" ]] && python3 -c 'import ipaddress,sys; ipaddress.IPv4Address(sys.argv[1])' "$IP" 2>/dev/null; then
  echo "=== Direct Gateway HTTPS (TLS + SNI, no DNS switching) ==="
  for host in azure-health.soldeskdj.store soldeskdj.store; do
    for path in / /api/health /api/dr-ready /api/restaurants; do
      probe "$host" "$path" --resolve "$host:443:$IP"
    done
  done
fi
echo "NOTE: HTTP success does not establish replication freshness or safe DB promotion."
exit "$bad"
