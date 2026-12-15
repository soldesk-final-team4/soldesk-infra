#!/usr/bin/env bash

set -euo pipefail

# ==========================================
# 01. 관리자 권한 확인
# ==========================================

if [[ "$EUID" -ne 0 ]]; then
    echo "관리자 권한으로 실행해야 합니다."
    exit 1
fi

# ==========================================
# 02. 필수 패키지 설치
# ==========================================

dnf install -y curl ca-certificates python3

# ==========================================
# 03. Docker 설치 여부 확인
# ==========================================

if ! command -v docker >/dev/null 2>&1 ||
   ! docker compose version >/dev/null 2>&1; then

    echo "Docker 및 Docker Compose 설치 시작"

    curl -fsSL \
      https://download.docker.com/linux/rhel/docker-ce.repo \
      -o /etc/yum.repos.d/docker-ce.repo

    dnf install -y \
      docker-ce \
      docker-ce-cli \
      containerd.io \
      docker-buildx-plugin \
      docker-compose-plugin

else
    echo "Docker 및 Docker Compose가 이미 설치되어 있습니다."
fi

# ==========================================
# 04. Docker 서비스 자동 실행 설정
# ==========================================

systemctl enable --now docker

# ==========================================
# 05. 설치 결과 검증
# ==========================================

docker --version
docker compose version
systemctl is-active docker
systemctl is-enabled docker

echo "Docker installation completed."

# ==========================================
# 06. Python 가상환경 및 AWS SDK 설치
# ==========================================

dnf install -y python3 python3-pip

if [[ ! -x /opt/soldesk-dr-venv/bin/python ]]; then
    python3 -m venv /opt/soldesk-dr-venv
fi

if ! /opt/soldesk-dr-venv/bin/python -c "import boto3"; then
    /opt/soldesk-dr-venv/bin/pip install boto3
fi

echo "Python environment setup completed."