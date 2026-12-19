#!/usr/bin/env bash
set -euo pipefail

ACTION="${1:-}"
case "$ACTION" in
  add|remove|verify) ;;
  *) echo "Usage: $0 add|remove|verify" >&2; exit 2 ;;
esac

: "${ARM_SUBSCRIPTION_ID:?ARM_SUBSCRIPTION_ID is required}"
: "${AZURE_DR_KEY_VAULT_NAME:?AZURE_DR_KEY_VAULT_NAME is required}"

# Match the fixed project names in infra/azure/main.tf and variables.tf.
# The vault itself and its secrets are outside the daily Terraform lifecycle.
KV_RG="soldesk-persistent-rg"
APP_RG="soldesk-rg"
VNET="SOL-vnet"
APP_SUBNET="SOL-app-snet"
SUBNET_ID="/subscriptions/${ARM_SUBSCRIPTION_ID}/resourceGroups/${APP_RG}/providers/Microsoft.Network/virtualNetworks/${VNET}/subnets/${APP_SUBNET}"

vault_args=(--subscription "$ARM_SUBSCRIPTION_ID" --resource-group "$KV_RG"
            --name "$AZURE_DR_KEY_VAULT_NAME" --only-show-errors)

read_vault() {
  az keyvault show "${vault_args[@]}" --output json
}

matching_rule() {
  jq -r --arg target "${SUBNET_ID,,}" '
    .properties.networkAcls.virtualNetworkRules[]?
    | .id
    | select((ascii_downcase) == $target)
  ' <<< "$1"
}

VAULT=$(read_vault)
jq -e '.properties.networkAcls | type == "object"' <<< "$VAULT" >/dev/null
EXISTING_RULE=$(matching_rule "$VAULT")

if [[ "$ACTION" == add || "$ACTION" == verify ]]; then
  # Fail closed rather than changing the persistent vault's security policy.
  if ! jq -e '.properties.publicNetworkAccess == "Enabled" and
              .properties.networkAcls.defaultAction == "Deny"' \
      <<< "$VAULT" >/dev/null; then
    echo "::error::Key Vault must have publicNetworkAccess=Enabled and defaultAction=Deny for selected-network service endpoint access."
    exit 1
  fi

  SUBNET=$(az network vnet subnet show \
    --subscription "$ARM_SUBSCRIPTION_ID" --resource-group "$APP_RG" \
    --vnet-name "$VNET" --name "$APP_SUBNET" --output json --only-show-errors)

  if ! jq -e --arg target "${SUBNET_ID,,}" '
    (.id | ascii_downcase) == $target and
    any(.serviceEndpoints[]?; .service == "Microsoft.KeyVault" and
        .provisioningState == "Succeeded")
  ' <<< "$SUBNET" >/dev/null; then
    echo "::error::Expected APP subnet or active Microsoft.KeyVault service endpoint is missing."
    exit 1
  fi

  SUBNET_ID=$(jq -er '.id' <<< "$SUBNET")
  if [[ -z "$EXISTING_RULE" ]]; then
    if [[ "$ACTION" == verify ]]; then
      echo "::error::Missing Key Vault APP subnet rule; run Azure Infrastructure CI/CD apply." >&2
      exit 1
    fi
    az keyvault network-rule add "${vault_args[@]}" \
      --subnet "$SUBNET_ID" --output none
    echo "Registered APP subnet in persistent Key Vault."
  else
    echo "APP subnet already registered; no change required."
  fi
else
  # Use the stored rule ID, even if the subnet was already destroyed.
  # Never remove IP rules or rules for other subnets.
  if [[ -n "$EXISTING_RULE" ]]; then
    az keyvault network-rule remove "${vault_args[@]}" \
      --subnet "$EXISTING_RULE" --output none
    echo "Removed APP subnet rule from persistent Key Vault."
  else
    echo "APP subnet rule already absent; no change required."
  fi
fi

# Confirm management-plane ACL state; the deployment must still check data-plane access.
VAULT=$(read_vault)
RULE=$(matching_rule "$VAULT")
if [[ ( "$ACTION" == add || "$ACTION" == verify ) && -z "$RULE" ]] ||
   [[ "$ACTION" == remove && -n "$RULE" ]]; then
  echo "::error::Key Vault APP subnet ACL did not reach the requested state."
  exit 1
fi
echo "Key Vault APP subnet ACL ($ACTION): PASS"
