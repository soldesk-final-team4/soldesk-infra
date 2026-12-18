#!/usr/bin/env bash
# One-time adoption of the project's existing apex Failover records.
# Writes Terraform state only; never applies/deletes DNS resources.
set -Eeuo pipefail
umask 077

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
DNS_DIR="$ROOT_DIR/infra/aws/stages/service-dns"
CF_DIR="$ROOT_DIR/infra/aws/stages/cloudfront"
ZONE_ID=Z021108911LKYR6GOH71L
DOMAIN=soldeskdj.store

: "${TF_STATE_BUCKET:?Set TF_STATE_BUCKET to the repository variable}"
: "${TF_VAR_azure_gateway_public_ip:?Set TF_VAR_azure_gateway_public_ip to the live Azure Gateway IPv4}"
python3 -c 'import ipaddress,sys; ipaddress.IPv4Address(sys.argv[1])' "$TF_VAR_azure_gateway_public_ip"

if [[ "$(aws sts get-caller-identity --query Account --output text)" != "350353785437" ]]; then
  echo "ERROR: Unexpected AWS account." >&2
  exit 1
fi

terraform -chdir="$DNS_DIR" init -input=false -backend-config="bucket=$TF_STATE_BUCKET"
terraform -chdir="$CF_DIR" init -input=false -backend-config="bucket=$TF_STATE_BUCKET"
TF_VAR_cloudfront_domain_name="$(terraform -chdir="$CF_DIR" output -raw distribution_domain_name)"
TF_VAR_cloudfront_hosted_zone_id="$(terraform -chdir="$CF_DIR" output -raw distribution_hosted_zone_id)"
[[ "$TF_VAR_cloudfront_domain_name" == *.cloudfront.net ]]
[[ "$TF_VAR_cloudfront_hosted_zone_id" == Z2FDTNDATAQYW2 ]]
export TF_VAR_cloudfront_domain_name TF_VAR_cloudfront_hosted_zone_id

LIVE="$(aws route53 list-resource-record-sets --hosted-zone-id "$ZONE_ID" \
  --query "ResourceRecordSets[?Name=='${DOMAIN}.' && Type=='A']" --output json)"

# Require exactly the dedicated pair observed in the project's DNS zone.
# The old secondary IP and old health check IDs are intentionally not fixed.
if ! jq -e --arg zone "$ZONE_ID" '
  type == "array" and length == 2 and
  (map(select(.SetIdentifier == "AWS-PRIMARY" and .Failover == "PRIMARY" and
              .AliasTarget.HostedZoneId == $zone and
              (.AliasTarget.DNSName | rtrimstr(".")) == "aws-health.soldeskdj.store")) | length == 1) and
  (map(select(.SetIdentifier == "AZURE-SECONDARY" and .Failover == "SECONDARY" and
              .AliasTarget == null and (.ResourceRecords | type == "array") and
              (.ResourceRecords | length == 1))) | length == 1)
' <<< "$LIVE" >/dev/null; then
  echo "ERROR: Unexpected apex records. No adoption performed." >&2
  exit 1
fi

STATE="$(terraform -chdir="$DNS_DIR" state pull)"
# The failed apply already made these four records/checks. Refuse to guess
# ownership or import historical health check IDs when any is missing.
for entry in aws_route53_record.aws_health aws_route53_record.azure_health \
             aws_route53_health_check.primary aws_route53_health_check.secondary; do
  if ! jq -e --arg entry "$entry" '
    [.resources[] | select(.module == null and .mode == "managed" and
      (.type + "." + .name) == $entry) | .instances[]] | length == 1
  ' <<< "$STATE" >/dev/null; then
    echo "ERROR: Missing or ambiguous prerequisite in Service DNS state: $entry" >&2
    exit 1
  fi
done

# Verify both destination addresses before any state write.
TO_IMPORT=()
for spec in 'web:AWS-PRIMARY' 'web_secondary:AZURE-SECONDARY'; do
  name="${spec%%:*}"
  identifier="${spec#*:}"
  entry="$(jq -ce --arg name "$name" '
    [.resources[] | select(.module == null and .mode == "managed" and
      .type == "aws_route53_record" and .name == $name) | .instances[].attributes]
  ' <<< "$STATE")"
  if [[ "$entry" == "[]" ]]; then
    TO_IMPORT+=("$spec")
  elif jq -e --arg identifier "$identifier" --arg zone "$ZONE_ID" --arg domain "$DOMAIN" '
      length == 1 and .[0].set_identifier == $identifier and .[0].zone_id == $zone and
      (.[0].name | rtrimstr(".")) == $domain and .[0].type == "A"
    ' <<< "$entry" >/dev/null; then
    echo "Already managed: aws_route53_record.$name ($identifier)"
  else
    echo "ERROR: Existing state address aws_route53_record.$name has a different identity." >&2
    echo "No automatic state rm or replacement. Review the state first." >&2
    exit 1
  fi
done

for spec in "${TO_IMPORT[@]}"; do
  name="${spec%%:*}"
  identifier="${spec#*:}"
  terraform -chdir="$DNS_DIR" import -input=false -lock-timeout=5m \
    -var-file=live-settings.json \
    "aws_route53_record.$name" "${ZONE_ID}_${DOMAIN}_A_${identifier}"
done

echo "===== Service DNS Plan (review only; no apply) ====="
terraform -chdir="$DNS_DIR" plan -input=false -lock-timeout=5m -var-file=live-settings.json
