#!/usr/bin/env bash

set -euo pipefail

# ==========================================
# SOL Dining - Argo CD Bootstrap
# 기존 IAM user1 / default Profile
# ==========================================

AWS_REGION="${AWS_REGION:-ap-northeast-2}"
CLUSTER_NAME="${CLUSTER_NAME:-SOL-EKS}"
KUBE_CONTEXT="sol-eks"

export AWS_REGION

# 로컬에서는 기존 AWS Profile 사용
# GitHub Actions에서는 OIDC 인증정보 사용
if [[ -z "${GITHUB_ACTIONS:-}" ]]; then
    export AWS_PROFILE="${AWS_PROFILE:-default}"
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

CHART_VERSION="$(cat "${SCRIPT_DIR}/argocd-chart-version.txt")"

if [[ -z "${CHART_VERSION}" ]]; then
  echo "ERROR: Argo CD chart version is empty."
  exit 1
fi

echo "=========================================="
echo "SOL Dining Argo CD Bootstrap"
echo "Cluster: ${CLUSTER_NAME}"
echo "Region : ${AWS_REGION}"
echo "Profile: ${AWS_PROFILE:-OIDC/Environment}"
echo "Chart  : ${CHART_VERSION}"
echo "=========================================="

# 1. AWS 인증 확인

aws sts get-caller-identity

ACCOUNT_ID="$(aws sts get-caller-identity \
  --query Account \
  --output text)"

if [[ "${ACCOUNT_ID}" != "350353785437" ]]; then
  echo "ERROR: Unexpected AWS account."
  exit 1
fi

# 2. EKS 접속 설정

if [[ "${SKIP_UPDATE_KUBECONFIG:-false}" != "true" ]]; then

    aws eks update-kubeconfig \
      --name "${CLUSTER_NAME}" \
      --region "${AWS_REGION}" \
      --alias "${KUBE_CONTEXT}"

fi

# 3. Kubernetes 관리자 권한 확인

if [[ "$(kubectl --context "${KUBE_CONTEXT}" \
  auth can-i create clusterrolebindings)" != "yes" ]]; then

  echo "ERROR: Kubernetes admin permission required."
  exit 1
fi

# 4. Worker Node 상태 확인

kubectl --context "${KUBE_CONTEXT}" get nodes

kubectl --context "${KUBE_CONTEXT}" wait \
  --for=condition=Ready \
  nodes --all \
  --timeout=300s

kubectl --context "${KUBE_CONTEXT}" get nodes \
  -L node.kubernetes.io/instance-type,topology.kubernetes.io/zone

# ==========================================
# 4-1. Metrics Server 준비 확인
# ==========================================
echo "===== Metrics Server API Check ====="
kubectl --context "${KUBE_CONTEXT}" wait \
  --for=condition=Available \
  apiservice/v1beta1.metrics.k8s.io \
  --timeout=180s
METRICS_READY=false
for i in $(seq 1 30); do
  if kubectl --context "${KUBE_CONTEXT}" \
    --request-timeout=10s \
    top nodes
  then
    METRICS_READY=true
    break
  fi
  echo "Waiting for Metrics Server: $i/30"
  sleep 5
done
if [[ "${METRICS_READY}" != "true" ]]; then
  echo "ERROR: Metrics Server is not ready."
  exit 1
fi
echo "Metrics Server readiness: PASS"

# 5. Helm Repository 등록

helm repo add argo \
  https://argoproj.github.io/argo-helm \
  --force-update

helm repo update

# 6. Argo CD 설치

helm upgrade --install argocd argo/argo-cd \
  --kube-context "${KUBE_CONTEXT}" \
  --namespace argocd \
  --create-namespace \
  --version "${CHART_VERSION}" \
  --values "${SCRIPT_DIR}/argocd-values.yaml" \
  --wait \
  --wait-for-jobs \
  --timeout 10m

# 7. Argo CD CRD 준비 확인

kubectl --context "${KUBE_CONTEXT}" wait \
  --for=condition=Established \
  crd/applications.argoproj.io \
  --timeout=120s

# 8. GitHub Application 연동

kubectl --context "${KUBE_CONTEXT}" apply \
  -f "${SCRIPT_DIR}/argocd-application.yaml"

# 9. GitOps 동기화 확인

kubectl --context "${KUBE_CONTEXT}" \
  -n argocd wait \
  --for=jsonpath='{.status.sync.status}'=Synced \
  application/sol-dining \
  --timeout=600s

echo "Waiting for Argo CD Application Healthy..."

if ! kubectl --context "${KUBE_CONTEXT}" \
    -n argocd wait \
    --for=jsonpath='{.status.health.status}'=Healthy \
    application/sol-dining \
    --timeout=600s; then

    echo "=========================================="
    echo "ERROR: Application Health Timeout"
    echo "=========================================="

    echo "===== Argo CD Application ====="

    kubectl --context "${KUBE_CONTEXT}" \
        get applications -n argocd || true

    kubectl --context "${KUBE_CONTEXT}" \
        describe application sol-dining \
        -n argocd || true

    echo "===== WEB/WAS Pods ====="

    kubectl --context "${KUBE_CONTEXT}" \
        get pods -n sol-dining -o wide || true

    echo "===== WEB/WAS Deployments ====="

    kubectl --context "${KUBE_CONTEXT}" \
        get deployments -n sol-dining || true

    echo "===== Ingress ====="

    kubectl --context "${KUBE_CONTEXT}" \
        describe ingress sol-web \
        -n sol-dining || true

    echo "===== Load Balancer Controller ====="

    kubectl --context "${KUBE_CONTEXT}" \
        get deployment aws-load-balancer-controller \
        -n kube-system || true

    kubectl --context "${KUBE_CONTEXT}" \
        logs -n kube-system \
        deployment/aws-load-balancer-controller \
        --all-containers=true \
        --tail=100 || true

    echo "===== Kubernetes Events ====="

    kubectl --context "${KUBE_CONTEXT}" \
        get events -n sol-dining \
        --sort-by='.lastTimestamp' || true

    exit 1
fi

echo "Application is Healthy."

# 10. WEB/WAS 배포 결과 확인

kubectl --context "${KUBE_CONTEXT}" \
  get applications -n argocd

kubectl --context "${KUBE_CONTEXT}" \
  get pods -n argocd

kubectl --context "${KUBE_CONTEXT}" \
  get pods -n sol-dining

kubectl --context "${KUBE_CONTEXT}" \
  get deployments -n sol-dining

echo "=========================================="
echo "Argo CD Bootstrap completed."
echo "SOL Dining GitOps deployment completed."
echo "=========================================="