#!/usr/bin/env bash

set -euo pipefail
umask 077

AWS_REGION="${AWS_REGION:-ap-northeast-2}"
CLUSTER_NAME="${CLUSTER_NAME:-SOL-EKS}"
KUBE_CONTEXT="sol-eks"
LOCAL_PORT=16443

BOOTSTRAP_ACTION="${1:-apply}"

case "${BOOTSTRAP_ACTION}" in
    apply|destroy)
        ;;
    *)
        echo "ERROR: Invalid bootstrap action."
        exit 1
        ;;
esac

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
# CloudFront 및 Route 53 사전 삭제
# EKS / Bastion 연결과 독립적으로 실행
# ------------------------------------------

if [[ "${BOOTSTRAP_ACTION}" == "destroy" ]]; then

    echo "=========================================="
    echo "CloudFront Pre-Cleanup"
    echo "=========================================="

    : "${TF_STATE_BUCKET:?TF_STATE_BUCKET is required}"

    # ------------------------------------------
    # Route 53 Service DNS 삭제
    # ------------------------------------------

    DNS_DIR="${ROOT_DIR}/infra/aws/stages/service-dns"

    terraform -chdir="${DNS_DIR}" init \
        -input=false \
        -backend-config="bucket=${TF_STATE_BUCKET}"

    DNS_RECORD="$(terraform -chdir="${DNS_DIR}" state pull |
        jq -cs '
            [.[] | .resources[] |
                select(
                    .module == null and
                    .mode == "managed" and
                    .type == "aws_route53_record" and
                    .name == "web"
                ) |
                .instances[] | .attributes
            ] |
            if length == 0 then null
            elif length == 1 then .[0]
            else error("Unexpected DNS record count")
            end
        ')"

    if [[ "${DNS_RECORD}" != "null" ]]; then

        TF_VAR_cloudfront_domain_name="$(printf '%s' "${DNS_RECORD}" |
            jq -er '.alias[0].name | select(length > 0)')"

        TF_VAR_cloudfront_hosted_zone_id="$(printf '%s' "${DNS_RECORD}" |
            jq -er '.alias[0].zone_id | select(length > 0)')"

        export TF_VAR_cloudfront_domain_name
        export TF_VAR_cloudfront_hosted_zone_id

        bash "${ROOT_DIR}/infra/aws/scripts/terraform-stage.sh" \
            service-dns destroy

    else

        echo "No managed Route 53 record. Skipping DNS destroy."

    fi

    # ------------------------------------------
    # CloudFront / WAF / OAC / Free Plan 삭제
    # ------------------------------------------

    bash "${ROOT_DIR}/infra/aws/scripts/terraform-stage.sh" \
        cloudfront destroy

    echo "CloudFront cleanup completed."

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
# EKS Add-ons Destroy
# ------------------------------------------

if [[ "${BOOTSTRAP_ACTION}" == "destroy" ]]; then

    echo "=========================================="
    echo "EKS Add-ons Cleanup"
    echo "=========================================="

    : "${TF_STATE_BUCKET:?TF_STATE_BUCKET is required}"

    export TF_VAR_kubeconfig_path="${KUBECONFIG}"
    export TF_VAR_kubeconfig_context="${KUBE_CONTEXT}"

    # Argo CD Application CRD 존재 여부 확인
    APP_CRD="$(kubectl get crd \
        applications.argoproj.io \
        --ignore-not-found \
        -o name)"

    # GitOps Application 삭제
    if [[ -n "${APP_CRD}" ]]; then

        kubectl delete application sol-dining \
            -n argocd \
            --ignore-not-found=true \
            --wait=true \
            --timeout=300s

    fi

    # Ingress 삭제
    kubectl delete ingress sol-web \
        -n sol-dining \
        --ignore-not-found=true \
        --wait=true \
        --timeout=600s

    # AWS ALB 삭제 여부 확인
    ALB_ARN="$(aws elbv2 describe-load-balancers \
        --region "${AWS_REGION}" \
        --query "LoadBalancers[?LoadBalancerName=='SOL-Web-ALB'].LoadBalancerArn | [0]" \
        --output text)"

    if [[ -n "${ALB_ARN}" && "${ALB_ARN}" != "None" ]]; then

        echo "Waiting for ALB deletion..."

        aws elbv2 wait load-balancers-deleted \
            --region "${AWS_REGION}" \
            --load-balancer-arns "${ALB_ARN}"

    fi

    # LBC Terraform Stage 삭제
    bash "${ROOT_DIR}/infra/aws/scripts/terraform-stage.sh" \
        lbc-release destroy

    echo "EKS Add-ons Cleanup completed."

    exit 0

fi


# ------------------------------------------
# 9. Worker Node 준비 확인
# ------------------------------------------

kubectl --context "${KUBE_CONTEXT}" \
    wait --for=condition=Ready nodes --all \
    --timeout=300s

# ------------------------------------------
# 10. LBC Terraform 접속 환경 설정
# ------------------------------------------

: "${TF_STATE_BUCKET:?TF_STATE_BUCKET is required}"

export TF_VAR_kubeconfig_path="${KUBECONFIG}"
export TF_VAR_kubeconfig_context="${KUBE_CONTEXT}"

# ------------------------------------------
# 11. Pod Identity Agent 확인
# ------------------------------------------

echo "Waiting for EKS Pod Identity Agent..."

kubectl --context "${KUBE_CONTEXT}" \
    rollout status daemonset/eks-pod-identity-agent \
    -n kube-system \
    --timeout=300s

# ------------------------------------------
# 12. AWS Load Balancer Controller 설치
# ------------------------------------------

echo "=========================================="
echo "AWS Load Balancer Controller Bootstrap"
echo "=========================================="

bash "${ROOT_DIR}/infra/aws/scripts/terraform-stage.sh" \
    lbc-release apply

# ------------------------------------------
# 13. AWS Load Balancer Controller 준비 확인
# ------------------------------------------

kubectl --context "${KUBE_CONTEXT}" \
    rollout status \
    deployment/aws-load-balancer-controller \
    -n kube-system \
    --timeout=300s

kubectl --context "${KUBE_CONTEXT}" \
    get ingressclass alb

echo "AWS Load Balancer Controller is Ready."

# ------------------------------------------
# 14. Argo CD 설치 및 GitOps 연동
# ------------------------------------------

export SKIP_UPDATE_KUBECONFIG=true

bash "${SCRIPT_DIR}/install-argocd.sh"


# ------------------------------------------
# CloudFront CDN / WAF / OAC 자동 생성
# ------------------------------------------

aws elbv2 wait load-balancer-available \
    --region "${AWS_REGION}" \
    --names SOL-Web-ALB

bash "${ROOT_DIR}/infra/aws/scripts/terraform-stage.sh" \
    cloudfront apply

CLOUDFRONT_DIR="${ROOT_DIR}/infra/aws/stages/cloudfront"

# ------------------------------------------
# CloudFront Origin 비밀 헤더 자동 적용
# ------------------------------------------

set +x

ORIGIN_VERIFY_VALUE="$(terraform -chdir="${CLOUDFRONT_DIR}" \
    output -raw origin_verify_header_value)"

if [[ ! "${ORIGIN_VERIFY_VALUE}" =~ ^[0-9a-f]+$ ]]; then
    echo "ERROR: Invalid Origin verification value."
    exit 1
fi

PATCH_FILE="${TEMP_DIR}/origin-verify-patch.json"

printf '%s' "${ORIGIN_VERIFY_VALUE}" | jq -Rs '
{
    metadata: {
        annotations: {
            "alb.ingress.kubernetes.io/conditions.sol-web":
                ([
                    {
                        field: "http-header",
                        httpHeaderConfig: {
                            httpHeaderName: "X-SOL-Origin-Verify",
                            values: [.]
                        }
                    }
                ] | tojson)
        }
    }
}' > "${PATCH_FILE}"

kubectl --context "${KUBE_CONTEXT}" \
    patch ingress sol-web \
    -n sol-dining \
    --type=merge \
    --patch-file="${PATCH_FILE}"

rm -f "${PATCH_FILE}"

echo "CloudFront Origin verification annotation applied."

# ------------------------------------------
# ALB Listener 비밀 헤더 적용 검증
# ------------------------------------------

ALB_ARN="$(aws elbv2 describe-load-balancers \
    --region "${AWS_REGION}" \
    --names SOL-Web-ALB \
    --query 'LoadBalancers[0].LoadBalancerArn' \
    --output text)"

LISTENER_ARN="$(aws elbv2 describe-listeners \
    --region "${AWS_REGION}" \
    --load-balancer-arn "${ALB_ARN}" \
    --query 'Listeners[?Port==`443`].ListenerArn | [0]' \
    --output text)"

HEADER_READY=false

for i in $(seq 1 60); do

    if [[ -n "${LISTENER_ARN}" && "${LISTENER_ARN}" != "None" ]] && \
        aws elbv2 describe-rules \
            --region "${AWS_REGION}" \
            --listener-arn "${LISTENER_ARN}" \
            --output json |
        jq -e --rawfile secret <(printf '%s' "${ORIGIN_VERIFY_VALUE}") '
            [.Rules[] |
                select(any(.Actions[]; .Type == "forward"))
            ] |
            length > 0 and
            all(.[];
                any(.Conditions[];
                    .Field == "http-header" and
                    (.HttpHeaderConfig.HttpHeaderName |
                        ascii_downcase) == "x-sol-origin-verify" and
                    .HttpHeaderConfig.Values == [$secret]
                )
            )
        ' >/dev/null; then

        HEADER_READY=true
        break

    fi

    echo "Waiting for ALB header verification rule..."
    sleep 5

done

unset ORIGIN_VERIFY_VALUE

if [[ "${HEADER_READY}" != "true" ]]; then
    echo "ERROR: ALB header verification rule is not ready."
    exit 1
fi

echo "ALB Origin verification rule is ready."

# ------------------------------------------
# CloudFront DNS 정보 동적 전달
# ------------------------------------------

TF_VAR_cloudfront_domain_name="$(terraform \
    -chdir="${CLOUDFRONT_DIR}" \
    output -raw distribution_domain_name)"

TF_VAR_cloudfront_hosted_zone_id="$(terraform \
    -chdir="${CLOUDFRONT_DIR}" \
    output -raw distribution_hosted_zone_id)"

: "${TF_VAR_cloudfront_domain_name:?CloudFront DNS is required}"
: "${TF_VAR_cloudfront_hosted_zone_id:?CloudFront Zone ID is required}"

export TF_VAR_cloudfront_domain_name
export TF_VAR_cloudfront_hosted_zone_id

# ------------------------------------------
# 15. Route 53 Service DNS 설정
# ------------------------------------------
bash "${ROOT_DIR}/infra/aws/scripts/terraform-stage.sh" \
    service-dns apply

echo "=========================================="
echo "EKS Auto Bootstrap completed."
echo "=========================================="