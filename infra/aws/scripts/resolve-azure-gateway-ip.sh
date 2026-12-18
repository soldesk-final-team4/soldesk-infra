#!/usr/bin/env bash
# DNS Apply must use the actual gateway's current Public IP, never a cached repo variable.
set -euo pipefail
: "${AZURE_SUBSCRIPTION_ID:?AZURE_SUBSCRIPTION_ID is required}"
gateway=$(az network public-ip show \
  --subscription "$AZURE_SUBSCRIPTION_ID" \
  --resource-group soldesk-rg   --name SOL-DR-gw-pip \
  --query '{ip:ipAddress,state:provisioningState}' -o json --only-show-errors)
ip=$(jq -er 'select(.state == "Succeeded") | .ip | select(type == "string")' <<< "$gateway")
python3 - "$ip" <<'PY'
import ipaddress, sys
try:
    ip = ipaddress.IPv4Address(sys.argv[1])
    if not ip.is_global or ip.is_multicast:
        raise ValueError()
    print(ip)
except ValueError:
    sys.exit("ERROR: Azure Gateway has no valid public IPv4.")
PY
