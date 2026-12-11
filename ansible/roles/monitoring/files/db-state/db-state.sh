#!/bin/bash
# SSM의 DB 전환 상태를 읽어 node-exporter textfile 지표로 쓴다.
# WAS(was/app.py)가 접속할 DB를 고를 때 보는 값과 같다. 읽기만 한다.
set -u

PARAMETER="${DB_STATE_PARAMETER:?DB_STATE_PARAMETER is required}"
REGION="${AWS_REGION:-ap-northeast-2}"
INTERVAL="${DB_STATE_INTERVAL:-60}"
OUT="${DB_STATE_OUT:-/textfile/db_state.prom}"
STATES=(NORMAL EC2_PRIMARY RECOVERING_RDS FAILING_OVER FAILING_BACK UNKNOWN)

# $1: 읽기 성공(1/0), $2: 현재 상태
write_metrics() {
  local ok="$1" current="$2" s v
  {
    echo "# HELP soldining_db_state_read_success 1 if the SSM parameter was read"
    echo "# TYPE soldining_db_state_read_success gauge"
    echo "soldining_db_state_read_success $ok"
    # 읽지 못했으면 상태를 쓰지 않는다. 옛 값을 정상처럼 보이게 하지 않는다.
    if [[ "$ok" == 1 ]]; then
      echo "# HELP soldining_db_failover_state 1 for the current DB failover state"
      echo "# TYPE soldining_db_failover_state gauge"
      for s in "${STATES[@]}"; do
        v=0
        [[ "$s" == "$current" ]] && v=1
        echo "soldining_db_failover_state{state=\"$s\"} $v"
      done
    fi
  } > "$OUT.tmp" && chmod 0644 "$OUT.tmp" && mv -f "$OUT.tmp" "$OUT"
}

read_state() {
  local value state s
  if ! value=$(aws ssm get-parameter --region "$REGION" --name "$PARAMETER" \
      --query Parameter.Value --output text --no-cli-pager \
      --cli-connect-timeout 5 --cli-read-timeout 10); then
    write_metrics 0 ""
    return
  fi
  state=$(jq -r '.state // empty' <<< "$value" 2>/dev/null)
  for s in "${STATES[@]}"; do
    if [[ "$s" == "$state" ]]; then
      write_metrics 1 "$state"
      return
    fi
  done
  # 앱이 모르는 값이면 DB 요청을 거부하므로 UNKNOWN으로 알린다.
  write_metrics 1 UNKNOWN
}

trap 'exit 0' TERM INT
while true; do
  read_state
  sleep "$INTERVAL" &
  wait $!
done