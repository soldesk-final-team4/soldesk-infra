#!/usr/bin/env bash

set -euo pipefail
umask 077

AWS_REGION="${AWS_REGION:-ap-northeast-2}"
CLUSTER_NAME="${CLUSTER_NAME:-SOL-EKS}"
KUBE_CONTEXT="sol-eks"
LOCAL_PORT=16443

export AWS_REGION
export CLUSTER_NAME

# GitHub Actions OIDC 인증정보 사용
unset AWS_PROFILE
unset AWS_DEFAULT_PROFILE

# 프로젝트 Root 경로
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"

cd "${ROOT_DIR}"

echo "=========================================="
echo "SOL Dining Argo CD Auto Bootstrap"
echo "=========================================="

# ------------------------------------------
# 1. AWS 인증 확인
# ------------------------------------------

ACCOUNT_ID="$(aws sts get-caller-identity \
    --query Account \
    --output text)"

if [[ "${ACCOUNT_ID}" != "350353785437" ]]; then
    echo "ERROR: Unexpected AWS account."
    exit 1
fi

# ------------------------------------------
# 2. Bastion 인스턴스 조회
# ------------------------------------------

BASTION_ID="$(terraform -chdir=infra/aws \
    output -raw bastion_instance_id)"

echo "Bastion ID: ${BASTION_ID}"

# ------------------------------------------
# 3. Bastion SSM Online 상태 확인
# ------------------------------------------

PING_STATUS=""

for i in $(seq 1 60); do

    PING_STATUS="$(aws ssm describe-instance-information \
        --region "${AWS_REGION}" \
        --filters "Key=InstanceIds,Values=${BASTION_ID}" \
        --query 'InstanceInformationList[0].PingStatus' \
        --output text)"

    if [[ "${PING_STATUS}" == "Online" ]]; then
        break
    fi

    echo "Waiting for Bastion SSM Agent..."
    sleep 5

done

if [[ "${PING_STATUS}" != "Online" ]]; then
    echo "ERROR: Bastion SSM Agent is not online."
    exit 1
fi

# ------------------------------------------
# 4. EKS API Endpoint 조회
# ------------------------------------------

EKS_ENDPOINT="$(aws eks describe-cluster \
    --name "${CLUSTER_NAME}" \
    --region "${AWS_REGION}" \
    --query 'cluster.endpoint' \
    --output text)"

EKS_HOST="${EKS_ENDPOINT#https://}"

echo "EKS Host: ${EKS_HOST}"

# ------------------------------------------
# 5. 임시 작업환경 및 종료 처리
# ------------------------------------------

TEMP_DIR="$(mktemp -d)"
export KUBECONFIG="${TEMP_DIR}/kubeconfig"

SSM_LOG="${TEMP_DIR}/ssm.log"
TUNNEL_PID=""

cleanup() {

    SESSION_ID="$(grep -oE \
        'SessionId: [a-zA-Z0-9_.-]+' \
        "${SSM_LOG}" 2>/dev/null |
        awk '{print $2}' |
        head -1 || true)"

    if [[ -n "${SESSION_ID}" ]]; then

        aws ssm terminate-session \
            --region "${AWS_REGION}" \
            --session-id "${SESSION_ID}" \
            >/dev/null 2>&1 || true

    fi

    if [[ -n "${TUNNEL_PID}" ]]; then
        kill "${TUNNEL_PID}" 2>/dev/null || true
    fi

    rm -rf "${TEMP_DIR}"
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ------------------------------------------
# 6. SSM Port Forwarding 시작
# ------------------------------------------

PARAMETERS="$(jq -nc \
    --arg host "${EKS_HOST}" \
    --arg port "${LOCAL_PORT}" \
    '{
        host: [$host],
        portNumber: ["443"],
        localPortNumber: [$port]
    }')"

aws ssm start-session \
    --region "${AWS_REGION}" \
    --target "${BASTION_ID}" \
    --document-name \
        AWS-StartPortForwardingSessionToRemoteHost \
    --parameters "${PARAMETERS}" \
    >"${SSM_LOG}" 2>&1 &

TUNNEL_PID=$!

# ------------------------------------------
# 7. kubeconfig 생성
# ------------------------------------------

aws eks update-kubeconfig \
    --name "${CLUSTER_NAME}" \
    --region "${AWS_REGION}" \
    --alias "${KUBE_CONTEXT}"

CLUSTER_REF="$(kubectl config view \
    --minify \
    -o jsonpath='{.contexts[0].context.cluster}')"

# SSM 터널 주소로 접속
# 실제 EKS 인증서 검증은 유지

kubectl config set-cluster "${CLUSTER_REF}" \
    --server="https://127.0.0.1:${LOCAL_PORT}" \
    --tls-server-name="${EKS_HOST}"

# ------------------------------------------
# 8. EKS API 연결 확인
# ------------------------------------------

API_READY=false

for i in $(seq 1 30); do

    if ! kill -0 "${TUNNEL_PID}" 2>/dev/null; then
        cat "${SSM_LOG}"
        echo "ERROR: SSM tunnel stopped."
        exit 1
    fi

    if kubectl --context "${KUBE_CONTEXT}" \
        --request-timeout=5s \
        get nodes >/dev/null 2>&1; then

        API_READY=true
        break

    fi

    echo "Waiting for EKS API..."
    sleep 5

done

if [[ "${API_READY}" != "true" ]]; then
    cat "${SSM_LOG}"
    echo "ERROR: Cannot connect to EKS API."
    exit 1
fi

# ------------------------------------------
# 9. 기존 Argo CD 설치 스크립트 실행
# ------------------------------------------

export SKIP_UPDATE_KUBECONFIG=true

bash "${SCRIPT_DIR}/install-argocd.sh"

echo "=========================================="
echo "Argo CD Auto Bootstrap completed."
echo "=========================================="