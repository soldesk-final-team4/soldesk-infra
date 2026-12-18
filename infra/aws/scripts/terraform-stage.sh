#!/usr/bin/env bash

set -Eeuo pipefail

ROOT_DIR="$(git rev-parse --show-toplevel)"

STAGE="${1:?Terraform stage is required}"
ACTION="${2:?Terraform action is required}"

: "${TF_STATE_BUCKET:?TF_STATE_BUCKET is required}"

#------------------------------------------------------------------------------
# Terraform 실행 디렉터리
#------------------------------------------------------------------------------

case "$STAGE" in

  infra)
    TF_DIR="${ROOT_DIR}/infra/aws"
    ;;

  ci-access)
    TF_DIR="${ROOT_DIR}/infra/aws/stages/ci-access"
    ;;

  lbc-release)
    TF_DIR="${ROOT_DIR}/infra/aws/stages/lbc-release"
    ;;

  # CloudFront CDN 및 보안 리소스 관리
  cloudfront)
    TF_DIR="${ROOT_DIR}/infra/aws/stages/cloudfront"
    ;;

  service-dns)
    TF_DIR="${ROOT_DIR}/infra/aws/stages/service-dns"
    ;;

  *)
    echo "ERROR: Invalid stage: $STAGE"
    exit 1
    ;;

esac

#------------------------------------------------------------------------------
# 실행 작업 검증
#------------------------------------------------------------------------------

case "$ACTION" in
  plan|apply|destroy)
    ;;
  *)
    echo "ERROR: Invalid action: $ACTION"
    exit 1
    ;;
esac

#------------------------------------------------------------------------------
# CI/CD 권한 삭제 방지
#------------------------------------------------------------------------------

if [[ "$STAGE" == "ci-access" && "$ACTION" == "destroy" ]]; then
  echo "ERROR: CI Access cannot be destroyed."
  exit 1
fi

#------------------------------------------------------------------------------
# 실행 정보
#------------------------------------------------------------------------------

echo "========================================"
echo "Terraform Stage  : $STAGE"
echo "Terraform Action : $ACTION"
echo "Terraform Dir    : $TF_DIR"
echo "========================================"

#------------------------------------------------------------------------------
# AWS 인증 확인
#------------------------------------------------------------------------------

aws sts get-caller-identity > /dev/null

#------------------------------------------------------------------------------
# Terraform Init
#------------------------------------------------------------------------------

terraform -chdir="$TF_DIR" init \
  -input=false \
  -backend-config="bucket=${TF_STATE_BUCKET}"

#------------------------------------------------------------------------------
# Service DNS Destroy: partial apply 및 외부 DNS 보호
#------------------------------------------------------------------------------

if [[ "$STAGE" == "service-dns" && "$ACTION" == "destroy" ]]; then

  DNS_STATE="$(terraform -chdir="$TF_DIR" state pull |
    jq -ces '
      if length == 0 then {"resources":[]}
      elif length == 1 and (.[0].resources | type == "array") then .[0]
      else error("Invalid Service DNS state")
      end
    ')"

  LIVE_APEX="$(aws route53 list-resource-record-sets \
    --hosted-zone-id Z021108911LKYR6GOH71L \
    --query "ResourceRecordSets[?Name=='soldeskdj.store.' && Type=='A']" \
    --output json)"

  # State에 없는 apex 레코드가 health-check DNS를 참조할 수 있다.
  # 이를 방치한 채 health 레코드/CloudFront만 삭제하지 않는다.
  if ! jq -en --argjson live "$LIVE_APEX" --argjson state "$DNS_STATE" '
    ($live | type == "array") and
    (([$live[] | (.SetIdentifier // "")] -
      [$state.resources[] |
        select(.module == null and .mode == "managed" and .type == "aws_route53_record") |
        .instances[].attributes |
        select(.zone_id == "Z021108911LKYR6GOH71L" and
               (.name | rtrimstr(".")) == "soldeskdj.store" and .type == "A") |
        (.set_identifier // "")]) | length == 0)
  ' >/dev/null; then
    echo "ERROR: Unmanaged apex A record blocks Service DNS destroy." >&2
    echo "Review ownership and import the dedicated Failover records before destroy." >&2
    exit 1
  fi

  MANAGED_COUNT="$(jq -er '[.resources[] | select(.mode == "managed") | .instances[]] | length' <<< "$DNS_STATE")"

  if [[ "$MANAGED_COUNT" == "0" ]]; then
    echo "No managed Service DNS resources in state. Skipping destroy."
    exit 0
  fi

  echo "Service DNS managed resource count: ${MANAGED_COUNT}"

  # destroy plan은 state에 저장된 실제 DNS 레코드를 삭제한다.
  # 이전 CF/Azure가 이미 삭제되었거나 partial apply인 경우에도
  # 필수 입력 변수의 프롬프트가 발생하지 않도록 destroy 전용 값을 전달한다.
  # 아래 예약 주소는 apply/plan 경로에는 절대 전달되지 않는다.
  unset DNS_STATE LIVE_APEX

fi

#------------------------------------------------------------------------------
# CloudFront Destroy 대상 확인
#------------------------------------------------------------------------------

if [[ "$STAGE" == "cloudfront" && "$ACTION" == "destroy" ]]; then

  MANAGED_COUNT="$(terraform -chdir="$TF_DIR" state pull |
    jq -es '
      if length == 0 then 0
      elif length == 1 and (.[0].resources | type == "array") then
        [.[0].resources[] |
          select(.mode == "managed") |
          .instances[]] | length
      else error("Invalid Terraform state")
      end
    ')"

  if [[ "$MANAGED_COUNT" == "0" ]]; then
    echo "No managed CloudFront resources in state. Skipping destroy."
    exit 0
  fi

  echo "CloudFront managed resource count: ${MANAGED_COUNT}"

fi


#------------------------------------------------------------------------------
# CloudFront 실행 모드 설정
#------------------------------------------------------------------------------

MODE_ARGS=()

if [[ "$STAGE" == "service-dns" && "$ACTION" == "destroy" ]]; then
  MODE_ARGS+=(
    "-var=cloudfront_domain_name=destroy-only.invalid"
    "-var=cloudfront_hosted_zone_id=Z2FDTNDATAQYW2"
    "-var=azure_gateway_public_ip=192.0.2.1"
  )
fi

if [[ "$STAGE" == "cloudfront" ]]; then

  if [[ "$ACTION" == "destroy" ]]; then
    MODE_ARGS+=("-var=destroy_mode=true")
  else
    MODE_ARGS+=("-var=destroy_mode=false")
  fi

fi


#------------------------------------------------------------------------------
# Service DNS: resolve live Azure Gateway and CloudFront values for plan/apply.
# Destroy intentionally has no Azure dependency and keeps its existing guard.
#------------------------------------------------------------------------------
if [[ "$STAGE" == "service-dns" && "$ACTION" != "destroy" ]]; then
  TF_VAR_azure_gateway_public_ip=$(bash "$ROOT_DIR/infra/aws/scripts/resolve-azure-gateway-ip.sh")
  CF_DIR="$ROOT_DIR/infra/aws/stages/cloudfront"
  terraform -chdir="$CF_DIR" init -input=false -backend-config="bucket=${TF_STATE_BUCKET}"
  TF_VAR_cloudfront_domain_name=$(terraform -chdir="$CF_DIR" output -raw distribution_domain_name)
  TF_VAR_cloudfront_hosted_zone_id=$(terraform -chdir="$CF_DIR" output -raw distribution_hosted_zone_id)
  [[ "$TF_VAR_cloudfront_domain_name" == *.cloudfront.net ]]
  [[ "$TF_VAR_cloudfront_hosted_zone_id" == Z2FDTNDATAQYW2 ]]
  export TF_VAR_azure_gateway_public_ip TF_VAR_cloudfront_domain_name TF_VAR_cloudfront_hosted_zone_id
  echo "Live Azure Gateway Public IP: $TF_VAR_azure_gateway_public_ip"
fi

#------------------------------------------------------------------------------
# Terraform Plan
#------------------------------------------------------------------------------

if [[ "$ACTION" == "plan" ]]; then

  terraform -chdir="$TF_DIR" plan \
    "${MODE_ARGS[@]}" \
    -input=false \
    -lock-timeout=5m

  exit 0

fi

#------------------------------------------------------------------------------
# Terraform Apply / Destroy
#------------------------------------------------------------------------------

umask 077

PLAN_DIR="$(mktemp -d)"
PLAN_FILE="${PLAN_DIR}/terraform.tfplan"

trap 'rm -f "$PLAN_FILE"; rmdir "$PLAN_DIR"' EXIT

PLAN_ARGS=()

if [[ "$ACTION" == "destroy" ]]; then
  PLAN_ARGS+=("-destroy")
fi

terraform -chdir="$TF_DIR" plan \
    "${MODE_ARGS[@]}" \
  "${PLAN_ARGS[@]}" \
  -input=false \
  -lock-timeout=5m \
  -out="$PLAN_FILE"

if [[ "$STAGE" == "service-dns" && "$ACTION" == "apply" ]]; then
  terraform -chdir="$TF_DIR" show -json "$PLAN_FILE" | jq -e '
    (.resource_changes | type == "array") and
    all(.resource_changes[]; (.change.actions | index("delete")) == null)
  ' >/dev/null || { echo "ERROR: Service DNS plan contains deletion/replacement." >&2; exit 1; }
fi

terraform -chdir="$TF_DIR" apply \
  -input=false \
  -lock-timeout=5m \
  "$PLAN_FILE"

echo "========================================"
echo "Terraform $STAGE $ACTION completed."
echo "========================================"