
#!/usr/bin/env bash

set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"

# ==========================================
# 01. Health Check 기본 설정
# ==========================================

WEB_URL="http://127.0.0.1/"
HEALTH_URL="http://127.0.0.1/api/health"

MAX_RETRIES=30
WAIT_SECONDS=5

# ==========================================
# 02. HTTP 응답 확인 함수
# ==========================================

check_http() {

    local code

    code=$(curl -sS \
        --max-time 10 \
        -o /dev/null \
        -w '%{http_code}' \
        "$1") || return 1

    [[ "$code" == "200" ]]
}

# ==========================================
# 03. WEB/WAS 컨테이너 실행 상태 확인
# ==========================================

for ((i=1; i<=MAX_RETRIES; i++)); do

    echo "Health check attempt: $i/$MAX_RETRIES"

    WEB_RUNNING=$(docker inspect \
      --format '{{.State.Running}}' sol-web \
      2>/dev/null || true)

    WAS_RUNNING=$(docker inspect \
      --format '{{.State.Running}}' sol-was \
      2>/dev/null || true)

    if [[ "$WEB_RUNNING" == "true" &&
          "$WAS_RUNNING" == "true" ]] &&
        check_http "$WEB_URL" &&
        check_http "$HEALTH_URL" &&
        check_http "http://127.0.0.1/api/dr-ready"; then

        echo "WEB container: PASS"
        echo "WAS container: PASS"
        echo "WEB HTTP check: PASS"
        echo "WAS API health check: PASS"

        docker ps --filter name=sol-web \
                  --filter name=sol-was

        exit 0

    fi

    sleep "$WAIT_SECONDS"

done

# ==========================================
# 04. 검증 실패 처리
# ==========================================

echo "ERROR: Health check failed."

docker ps -a --filter name=sol-web \
             --filter name=sol-was

exit 1
