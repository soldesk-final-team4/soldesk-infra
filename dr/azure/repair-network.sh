#!/usr/bin/env bash
# Reconcile both routers without changing VM images, app containers or databases.
set -euo pipefail
umask 077
cd "$(dirname "$0")/../.."
export AWS_REGION=ap-northeast-2 AWS_ACCOUNT_ID=350353785437 AWS_PAGER=""
[[ $(az account show --query id -o tsv) == 06163644-fc25-4087-9e04-29dcb55e1d92 ]]
ip=$(bash infra/azure/scripts/resolve-aws-rds-ip.sh required)
vault=sol-dr-kv
identity=$(az vm show -g soldesk-rg -n SOL-DR-app-vm --query identity.userAssignedIdentities -o json |
  jq -er 'if length==1 then .[].clientId else error("Expected exactly one assigned identity") end')
[[ $identity =~ ^[a-fA-F0-9-]{36}$ ]]
bash dr/azure/repair-router.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
tar -C dr/azure -czf "$tmp/network.tar.gz" install-tailscale.sh configure-tailscale.py \
    configure-local-routing.sh sol-azure-local-routing.service
{
  cat <<'REMOTE'
#!/bin/bash
set -euo pipefail
umask 077
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
base64 -d <<'PAYLOAD' | tar -xz
REMOTE
  base64 "$tmp/network.tar.gz"
  echo PAYLOAD
  printf 'bash install-tailscale.sh %q %q %q %q %q\n' "$vault" "$identity" \
    '10.20.21.0/24' 'tag:sol-azure-dr' "$ip"
} > "$tmp/run"
bash -n "$tmp/run"
az vm run-command invoke -g soldesk-rg -n SOL-DR-app-vm --command-id RunShellScript \
    --scripts @"$tmp/run" --query 'value[].message' -o tsv > "$tmp/report"
grep -E '^SOL_DR_[A-Z_]+$' "$tmp/report" || true
grep -qx SOL_DR_TAILSCALE_RDS_TCP_SUCCESS "$tmp/report" || {
  echo "Azure VM → $ip:3306 failed. Check route approvals, stale /32 routes, ACLs, and SG." >&2
  exit 1
}
