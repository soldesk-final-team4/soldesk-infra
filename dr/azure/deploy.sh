
#!/usr/bin/env bash

set -Eeuo pipefail
umask 077

DEPLOY_STAGE="INITIALIZATION"

trap 'rc=$?; printf "SOL_DR_DEPLOY_FAILED stage=%s line=%s exit=%s\n" "$DEPLOY_STAGE" "$LINENO" "$rc" >&2; exit "$rc"' ERR

# ==========================================
# 01. 관리자 권한 및 작업 경로 확인
# ==========================================

if [[ "$EUID" -ne 0 ]]; then
    echo "관리자 권한으로 실행해야 합니다."
    exit 1
fi

cd "$(dirname "${BASH_SOURCE[0]}")"

# ==========================================
# 02. 외부에서 전달받을 변수 설정
# ==========================================

KEY_VAULT_NAME="${1:?Key Vault name required}"
IDENTITY_CLIENT_ID="${2:?Identity Client ID required}"
IMAGE_TAG="${3:?ECR image tag required}"
TAILSCALE_ROUTES="${4:?Azure advertised routes required}"
TAILSCALE_TAG="${5:?Expected Tailnet tag required}"
RDS_IP="${6:?Live RDS private IP required}"

# ==========================================
# 03. AWS ECR 이미지 주소 설정
# ==========================================

REGISTRY="350353785437.dkr.ecr.ap-northeast-2.amazonaws.com"

export WEB_IMAGE="${REGISTRY}/sol-web:${IMAGE_TAG}"
export WAS_IMAGE="${REGISTRY}/sol-was:${IMAGE_TAG}"

# ==========================================
# 04. Docker 및 Python 실행 환경 구축
# ==========================================

echo "[STEP 1] Docker installation"

bash install-docker.sh

echo "[STEP 1b] Azure Tailscale router enrollment"
bash install-tailscale.sh "$KEY_VAULT_NAME" "$IDENTITY_CLIENT_ID" "$TAILSCALE_ROUTES" "$TAILSCALE_TAG" "$RDS_IP"

# ==========================================
# 05. 기존 Compose 프로젝트 확인
# ==========================================

PROJECT_NAME="azure"
EXISTING_PROJECT=""

for container in sol-web sol-was; do

    if docker container inspect "$container" \
        >/dev/null 2>&1; then

        OWNER=$(docker inspect \
          --format '{{index .Config.Labels "com.docker.compose.project"}}' \
          "$container")

        if [[ -z "$OWNER" || "$OWNER" == "<no value>" ]]; then
            echo "Existing container is not managed by Compose: $container"
            exit 1
        fi

        if [[ -n "$EXISTING_PROJECT" &&
              "$EXISTING_PROJECT" != "$OWNER" ]]; then
            echo "Existing Compose project mismatch."
            exit 1
        fi

        EXISTING_PROJECT="$OWNER"

    fi

done

if [[ -n "$EXISTING_PROJECT" ]]; then
    PROJECT_NAME="$EXISTING_PROJECT"
fi

export COMPOSE_PROJECT_NAME="$PROJECT_NAME"

# ==========================================
# 06. 임시 Docker 인증정보 저장 경로
# ==========================================

export DOCKER_CONFIG
DOCKER_CONFIG=$(mktemp -d)

trap 'rm -rf -- "$DOCKER_CONFIG"' EXIT

# ==========================================
# 07. Key Vault 인증정보 조회 및 ECR 로그인
# ==========================================

echo "[STEP 2] Key Vault and ECR authentication"

/opt/soldesk-dr-venv/bin/python \
    configure-secrets.py \
    "$KEY_VAULT_NAME" \
    "$IDENTITY_CLIENT_ID" \
    "$REGISTRY" "${7:?RDS hostname required}" "${8:?Azure MySQL hostname required}"

# ==========================================
# 08. Docker Compose 구성 검증
# ==========================================

echo "[STEP 3] Compose validation"

docker compose -f compose.yaml config --quiet

# ==========================================
# 09. WEB/WAS 이미지 다운로드
# ==========================================

echo "[STEP 4] Download WEB/WAS images"

docker compose -f compose.yaml pull

# ==========================================
# 10. WEB/WAS 컨테이너 실행
# ==========================================

echo "[STEP 5] Start WEB/WAS containers"

docker compose -f compose.yaml up -d

# ==========================================
# 11. 실행 상태 확인
# ==========================================

docker compose -f compose.yaml ps

# ==========================================
# 12. Health Check 실행
# ==========================================

echo "[STEP 6] Health check"

bash healthcheck.sh

echo "Azure DR deployment completed."
