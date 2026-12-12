# EC2_PRIMARY에서 RDS로 복귀하는 테스트 절차

**먼저 GitHub Actions의 DB Failback에서 `status`만 실행한다.** 현재 쓰기 DB가 EC2라면 DB Failover를 다시 실행하지 않는다. 아래 절차는 첨부한 저장소의 MySQL 8.4, 단일 AZ RDS, `soldining` InnoDB 테이블 4개 구성을 전제로 한다.

## 1. 변경 적용과 현재 상태 확인

- 전체 ZIP을 사용할 때는 숨김 폴더 `.github`도 함께 적용한다. 원본과 같은 커밋에서 패치를 적용할 경우 `git apply --check soldesk-ha.patch`와 `git apply soldesk-ha.patch`를 순서대로 실행한다. 두 방법 중 하나만 선택한다.
- 워크플로는 `main`의 코드를 사용한다. 이번 수정에 Terraform apply, `db-init`, EC2 재생성은 필요 없다. `AWS_AUTO_DEPLOY=true`이면 DB 파일을 main에 반영할 때 인프라 CD도 시작될 수 있다. EC2_PRIMARY에서 기존 NORMAL 보호 검사가 배포를 차단하는 것은 정상이다. 보호 검사를 우회하지 않는다.
- 이전 로그의 검토 번호 `48992816069-1`에는 데이터 지문이 없다. 기존 실행의 Re-run 대신 새 검토를 생성한다. 공유된 로그는 첫 `review-check`에서 끝났으며 해당 실행의 스냅샷 생성과 DB 교체는 그 뒤 단계다. 이후 다른 실행이 있었는지는 `status`와 SSM 명령 이력에서 확인한다.
- DB 상태는 `EC2_PRIMARY`, 앱 Secret은 EC2용, EC2는 `server_id=2002`, `read_only=0`, `super_read_only=0`, 복제 채널 없음이 기준이다. `promotion-started`와 `primary-promoted`가 있어야 한다. RDS가 정지·격리 상태라면 `status`에 EC2 정보만 나올 수 있다.
- `failback-prepare-started`, `failback-reverse-ready`, `failback-fenced` 중 하나라도 있거나 SSM 명령이 아직 실행 중이면 새 검토·복원을 중단하고 아래 중단 대응표를 본다. 기존 `failback-review-ready`만 남은 경우에는 검토를 갱신할 수 있다.

## 2. GitHub Actions 입력값

DB Failback에서 작업별로 새 실행을 만든다. 표에서 ‘비움’은 입력하지 않는 값이다. `rds_data_reviewed`는 실제 대조를 마친 뒤 `prepare`에서만 체크한다.

| 순서 | operation | confirm_failback | approved_run_id | rds_data_reviewed | 확인할 결과 |
|---|---|---|---|---|---|
| 1 | `status` | 비움 | 비움 | 해제 | 위의 EC2 상태와 진행 중인 작업 확인 |
| 2 | `review` | 비움 | 비움 | 해제 | 필요시 RDS 시작·격리·읽기 전용 설정 후 새 Review ID 출력 |
| 3 | `verify-review` | 비움 | 새 Review ID | 해제 | 데이터 교체, 스냅샷 생성, 라우팅 변경 없이 재검증 |
| 4 | `prepare` | `PREPARE` | 같은 Review ID | 체크 | 관리자 승인 후 RDS 교체, 역방향 복제 시작, Seed run ID와 스냅샷 이름 기록 |
| 5 | `status` | 비움 | 비움 | 해제 | EC2 쓰기 유지, RDS 읽기 전용, RDS가 EC2를 복제 |
| 6 | `cutover` | `FAILBACK` | **Seed run ID** | 해제 | 별도 승인 후 쓰기 중지, 최종 비교, 정방향 복제와 NORMAL 확인 |
| 7 | `status` | 비움 | 비움 | 해제 | RDS 쓰기 가능, EC2 읽기 전용, WAS 준비 상태와 새 예약 확인 |

**4단계에서 격리된 기존 RDS의 `soldining` 데이터베이스를 삭제하고 EC2 덤프로 다시 만든다.** 기존 RDS에만 남은 예약·메뉴·식당·신청 내역을 먼저 확인하고 보존 또는 반영한다. 검토 지문은 검토 이후 RDS 내용이 유지됐는지 검사한다. EC2로 옮기지 못한 과거 거래까지 확인해 주지는 않는다. 특히 unplanned 전환에서는 유실 범위가 불명확할 수 있다.

- `prepare`, `resume-reverse`, `cutover`에는 GitHub Environment `db-failback-approval`이 필요하다. Settings → Environments에서 Required reviewers에 개인 관리자 계정을 지정하고 Prevent self-review를 켠다. 요청자와 다른 지정 관리자가 승인해야 한다. 기존 설정을 바꾸기 전에 저장소의 지원 요금제와 보호 규칙을 확인한다. 저장소에 포함된 `scripts/configure-failback-approval.sh`는 대상 저장소 이름과 기존 규칙 변경 범위를 확인한 뒤 관리자가 사용한다.
- 성공한 Failover의 자동 후속 작업은 검토까지만 한다. `prepare` 뒤에도 EC2가 Primary이며 자동 Failover는 해제 상태다. `cutover` 동안에는 앱 요청이 일시 실패할 수 있다. 정상 복귀 후 자동 Failover는 기존 동의 변수와 토큰이 갖춰진 경우에만 다시 활성화된다.
- 두 복제 스레드가 `Yes`, 두 오류 코드가 0이고 지연이 안정적으로 0에 가까운지 확인한다. `Replicate_Wild_Do_Table`은 `soldining.%`여야 한다. 역방향 RDS 외부 소스는 기존 설정처럼 TLS 암호화만 사용하며 EC2 서버 인증서 신원 검증은 켜져 있지 않다. 정방향은 서버 인증서까지 검증한다.

## 3. 오류 판정과 중단 대응

`mysql-bin-changelog.000466:545 → .000467:158`은 로그 교체 때 나타날 수 있다. 위치 숫자만으로 쓰기 유무를 판단할 수 없다. 새 코드는 검토 ID와 RDS UUID, 원래 복제 소스, 스키마·행 데이터 SHA-256을 확인한다. 로그 파일이 바뀌면 `SHOW BINLOG EVENTS`로 검토 위치부터 새 파일의 끝까지 `Rotate`, `Format_desc`, `Previous_gtids`가 정확히 이어지는 경우만 허용한다. 이전 파일의 마지막 부분이나 중간 파일에 거래가 있으면 최종 내용이 같아도 중단한다.

| 상황 | 조치 |
|---|---|
| `Legacy or invalid review` | 백업·복원 시작 표시가 없는지 확인한 뒤 새 `review`를 실행한다. |
| `Cannot prove rotation only` / 지문 불일치 | 로그 보관 기간, 조회 권한, 이전 RDS 쓰기·DDL 이력을 확인한다. 파일 누락, 알 수 없는 이벤트, 같은 파일 내 위치 변경, 32회 초과 교체도 차단된다. 필요한 거래를 보존하고 재검토한다. |
| 스냅샷 또는 덤프 실패 | 진행 중인 SSM 명령, RDS 읽기 전용, EC2 디스크 여유와 binlog 보관을 점검한다. 실패한 덤프는 자동 복원하지 않는다. |
| `seed` 도중 실패 또는 `UNCONFIRMED` | 복구 보안 그룹을 유지하고 RDS의 실제 `@@read_only`를 확인한다. 컨트롤러는 오류 시 읽기 전용 복구를 시도하지만 강제 종료·AWS 인증 만료 시 보장되지 않는다. 부분 복원을 의심하면 스냅샷과 `/opt/sol-mysql/failback-runs/<Seed ID>/`를 보존한다. |
| 복원 완료 후 역방향 시작만 중단 | `EC2_PRIMARY`와 원본 Seed ID, 외부 소스와 체크포인트를 확인한다. `resume-reverse`의 `confirm_failback`에 원본 Seed ID를 입력하고 나머지는 비운 뒤 별도 승인을 받는다. 이미 `failback-reverse-ready`가 있으면 상태를 확인한다. |
| `FAILING_BACK` 또는 `failback-fenced` | 자동 재시도를 멈추고 두 DB 쓰기 상태, 마지막 복제 좌표, 앱 라우팅, 마지막 SSM 명령을 확인한다. 임의로 마커 삭제, NORMAL 강제 설정, 양쪽 쓰기 허용을 하지 않는다. |

덤프와 스냅샷은 보관 비용과 개인정보를 포함할 수 있다. 검증을 마친 뒤 팀의 보존 기준에 따라 관리한다. 작은 EC2에서는 덤프 공간과 지문 계산 시간, AWS 역할 세션 만료 시간을 미리 확인한다.

## 4. AWS 접속 없이 검증하기

이번 로컬 실행에서는 자동화·검토·컨트롤러·정합성 테스트 40개, WAS 테스트 7개, Prometheus 규칙 33개 검사와 Alertmanager 메시지 렌더링이 통과했다. Docker MySQL 8.4.13 두 대에서 연속 로그 교체, 동일 건수 데이터 수정 및 원복 차단, 백업 후 EC2 쓰기 반영, 역복제 재개, 최종 대조와 정방향 복제까지 확인했다. 로컬 k6는 5회 쓰기 중 성공 4건이 DB와 일치했고 장애 중 503 응답 1건은 DB에 없었다.

인프라·DB 워크플로 4개에서 `allowed-account-ids`를 지원하는 `configure-aws-credentials@v6`를 사용한다. GitHub 호스팅 러너와 `AWS_ACCOUNT_ID` 등 기존 변수가 필요하다. Slack 템플릿은 Alertmanager의 Go 템플릿에서 동작하도록 기본값 표현을 수정했다. 이 변경은 모니터링 호스트에 Ansible 설정이 배포되어야 적용된다.

저장소 최상위에서 실행한다. 각 명령은 독립적으로 실행할 수 있다.

```bash
# Python 3, Bash, jq
python3 -B -m unittest discover -s tests -p 'test_*.py'

# 로컬 Docker, OpenSSL, mysql:8.4 이미지. 별도 내부 네트워크와 임시 DB 두 대 사용
bash tests/ha/mysql-failback.sh

# was/requirements.txt, OpenSSL, k6가 설치된 환경. 임시 SQLite와 로컬 HTTPS 사용
python3 tests/ha/k6-local.py

# Jinja2, PyYAML, promtool, amtool이 설치된 환경. 실제 Slack 전송 없음
python3 tests/ha/check-monitoring.py
```

MySQL 테스트는 Secrets Manager를 모의 처리하고 RDS 전용 프로시저를 일반 MySQL 명령으로 바꿔 실행한다. k6 로컬 테스트는 9초 동안 503 응답을 주고 세 번 연속 성공하는지 본다. 이 시험으로 실제 AWS RTO·RPO를 판단할 수 없다.

## 5. 별도 HA 환경에서 k6 측정하기

전용 MEMBER 계정과 다른 실행과 겹치지 않는 7일 예약 범위를 사용한다. 테스트 대상 `BASE_URL`, `ACCESS_TOKEN`, `RESTAURANT_ID`, `MENU_ID`, 한국 시간 기준 1~83일 뒤의 `TEST_DATE`, 계정의 `MEMBER_SUB`를 준비한다. 실서비스 고객 계정이나 운영 예약 범위를 사용하지 않는다. 별도 셸에서 활동 중인 테스트를 관찰하며 장애를 주입하고 시각을 기록한다.

```bash
# 로컬 셸에서 인증 정보가 로그에 남지 않도록 주의한다.
umask 077
DURATION=20m k6 run --log-format raw tests/ha/reservations.js 2>ha.log

# 부하 종료 후 이 계정의 쓰기를 멈추고 복제 지연이 해소된 시점에 각각 수집한다.
# Terraform backend와 AWS 읽기·SSM 실행 권한 필요. 격리·정지된 RDS에는 실행하지 않는다.
bash tests/ha/snapshot.sh ec2 "$MEMBER_SUB" "$TEST_DATE" >ec2.tsv
bash tests/ha/snapshot.sh rds "$MEMBER_SUB" "$TEST_DATE" >rds.tsv
python3 tests/ha/reconcile.py ha.log ec2.tsv --t0 "$FAULT_UTC" >ec2-report.json
python3 tests/ha/reconcile.py ha.log rds.tsv --t0 "$FAULT_UTC" >rds-report.json
```

`FAULT_UTC`는 테스트 중 실제 장애 주입 또는 전환 개시 시각을 시간대가 포함된 ISO 8601로 기록한다. 요청 전후 구간이 모두 있어야 한다. 테스트 종료 전에 복구 후 쓰기 표본이 최소 3건 쌓이게 한다.

- `fault_to_recovery_seconds`는 마지막 실패 뒤 연속 3회 성공 중 첫 성공까지 걸린 시간이다. 쓰기 간격이 10초이므로 표본 오차가 있다. 실패를 관측하지 못한 `no_failure_observed`를 RTO 0초로 해석하지 않는다.
- `missing_ack`, `mismatched_ack`, `duplicate_keys`, `unexpected_rows`와 응답이 없었지만 DB에 존재하는 `unacknowledged_but_present`를 확인한다. `sampled_affected_ack_window_seconds`는 장애 전 성공 응답 중 누락·불일치한 가장 오래된 표본과 장애 시각의 차이다. 전체 DB의 RPO 보장값이 아니다.
- 대조 도구 종료 코드 1은 정합성 이상, 2는 입력 오류 또는 표본 부족이다. k6의 인증·WAF 오류 및 누락된 반복도 따로 확인한다. Prometheus 수집 상태, Grafana의 복제 방향·지연과 Slack의 발생·복구 알림은 실제 테스트 환경에서 별도로 확인한다.
