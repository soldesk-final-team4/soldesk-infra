#!/usr/bin/env bash
# Reconcile both routers without changing VM images, app containers or databases.
set -euo pipefail
umask 077
cd "$(dirname "$0")/../.."
export AWS_REGION=ap-northeast-2 AWS_ACCOUNT_ID=350353785437 AWS_PAGER=""
[[ $(az account show --query id -o tsv) == 06163644-fc25-4087-9e04-29dcb55e1d92 ]]
ip=$(bash infra/azure/scripts/resolve-aws-rds-ip.sh required)
if [[ -n "${RDS_IP:-}" && "$RDS_IP" != "$ip" ]]; then
  echo "RDS address changed during deployment. Re-run sync-rds before deploying." >&2
  exit 1
fi
vault="${AZURE_DR_KEY_VAULT_NAME:-sol-dr-kv}"
[[ "$vault" =~ ^[a-zA-Z0-9-]{3,24}$ ]]
routes="${AZURE_DR_TAILSCALE_ROUTES:-10.20.21.0/24}"
tag="${AZURE_DR_TAILSCALE_TAG:-tag:sol-azure-dr}"
# Wait for the freshly provisioned VM agent before running a script.
agent_ready=false
for _ in {1..18}; do
  status=$(az vm get-instance-view -g soldesk-rg -n SOL-DR-app-vm --query 'instanceView.vmAgent.statuses[].code' -o tsv) || {
    echo "Cannot inspect SOL-DR-app-vm. Check Azure apply and VM permissions." >&2
    exit 1
  }
  if grep -iqx 'ProvisioningState/succeeded' <<< "$status"; then agent_ready=true; break; fi
  sleep 10
done
[[ "$agent_ready" == true ]] || { echo 'Azure VM agent not ready' >&2; exit 1; }
identity=$(az vm show -g soldesk-rg -n SOL-DR-app-vm --query identity.userAssignedIdentities -o json |
  jq -er 'if length==1 then .[].clientId else error("Expected exactly one assigned identity") end')
[[ $identity =~ ^[a-fA-F0-9-]{36}$ ]]
if [[ -n "${AZURE_DR_IDENTITY_CLIENT_ID:-}" && "${identity,,}" != "${AZURE_DR_IDENTITY_CLIENT_ID,,}" ]]; then
  echo 'Unexpected managed identity on rebuilt Azure VM' >&2
  exit 1
fi
bash dr/azure/repair-router.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
tar -C dr/azure -czf "$tmp/network.tar.gz" install-tailscale.sh configure-tailscale.py \
    configure-local-routing.sh sol-azure-local-routing.service wait-rds-path.py
{
  cat <<'REMOTE'
#!/bin/bash
set -euo pipefail
umask 077
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
if ! command -v python3 >/dev/null || ! command -v curl >/dev/null; then
  dnf install -y python3 curl ca-certificates
fi
base64 -d <<'PAYLOAD' | tar -xz
REMOTE
  base64 "$tmp/network.tar.gz"
  echo PAYLOAD
  printf 'bash install-tailscale.sh %q %q %q %q %q\n' "$vault" "$identity" \
    "$routes" "$tag" "$ip"
} > "$tmp/run"
bash -n "$tmp/run"
az vm run-command invoke -g soldesk-rg -n SOL-DR-app-vm --command-id RunShellScript \
    --scripts @"$tmp/run" --query 'value[].message' -o tsv > "$tmp/report"
grep -E '^SOL_DR_[A-Z_]+$|^SOL_DR_RDS_WAIT attempt=[0-9]+ status=(ROUTE_PENDING|TCP_PENDING|PASS)$' "$tmp/report" || true
grep -qx SOL_DR_TAILSCALE_RDS_TCP_SUCCESS "$tmp/report" || {
  echo "Azure VM → $ip:3306 failed. Check route approvals, stale /32 routes, ACLs, and SG." >&2
  exit 1
}
