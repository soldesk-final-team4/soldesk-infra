#!/usr/bin/env bash
# 배포 후 WAS 연동 점검. 사용법: ./scripts/verify-was.sh https://서비스도메인
# 로그인(Cognito) 흐름 자체는 브라우저에서 직접 확인해야 한다.
set -u
BASE="${1:?사용법: $0 https://서비스도메인}"
BASE="${BASE%/}"
fail=0
ok()  { echo "PASS  $1"; }
bad() { echo "FAIL  $1"; fail=1; }

status() { curl -s -o /tmp/verify_body -w '%{http_code}' "$@"; }

# 1) 프로세스 살아 있음
[ "$(status "$BASE/api/health")" = 200 ] && ok "/api/health 200" || bad "/api/health"

# 2) DB 연결 (SELECT 1)
code=$(status "$BASE/api/ready")
[ "$code" = 200 ] && ok "/api/ready 200 (DB 연결)" || bad "/api/ready $code  → RDS 접속, SG, CA 인증서, Secret 권한 확인"

# 3) Cognito 설정이 내려오는지, 데모 모드가 꺼져 있는지
code=$(status "$BASE/api/config")
if [ "$code" = 200 ]; then
  python3 - <<'PY' && ok "/api/config: demo=false, Cognito 값 있음" || bad "/api/config: demo가 true이거나 Cognito 값이 비어 있음"
import json,sys
d=json.load(open('/tmp/verify_body'))
sys.exit(0 if d.get('demo') is False and d.get('cognito_domain','').startswith('https://') and d.get('client_id') else 1)
PY
else
  bad "/api/config $code"
fi

# 4) 테이블/조회
[ "$(status "$BASE/api/restaurants")" = 200 ] && ok "/api/restaurants 200 (테이블 존재)" || bad "/api/restaurants  → init-db 실행 여부 확인"

# 5) 인증이 실제로 동작하는지
[ "$(status "$BASE/api/me")" = 401 ] && ok "토큰 없이 /api/me → 401" || bad "토큰 없이 /api/me가 401이 아님"

# 6) 데모 토큰이 통하면 DEMO_MODE=true (매우 위험)
code=$(status -H 'Authorization: Bearer demo-admin' "$BASE/api/me")
[ "$code" = 401 ] && ok "demo-admin 토큰 거부 (DEMO_MODE=false)" || bad "demo-admin 토큰이 통과함($code) → DEMO_MODE=true. 즉시 수정"

exit $fail
