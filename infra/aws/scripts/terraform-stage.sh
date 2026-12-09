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
# Terraform Plan
#------------------------------------------------------------------------------

if [[ "$ACTION" == "plan" ]]; then

  terraform -chdir="$TF_DIR" plan \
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
  "${PLAN_ARGS[@]}" \
  -input=false \
  -lock-timeout=5m \
  -out="$PLAN_FILE"

terraform -chdir="$TF_DIR" apply \
  -input=false \
  -lock-timeout=5m \
  "$PLAN_FILE"

echo "========================================"
echo "Terraform $STAGE $ACTION completed."
echo "========================================"