# EC2_PRIMARY에서 RDS로 복귀하는 테스트 절차

**먼저 GitHub Actions의 DB Failback에서 `status`만 실행한다.** 현재 쓰기 DB가 EC2라면 DB Failover를 다시 실행하지 않는다. 아래 절차는 첨부한 저장소의 MySQL 8.4, 단일 AZ RDS, `soldining` InnoDB 테이블 4개 구성을 전제로 한다.

## 스냅샷 생성 후 backup에서 멈춘 실행

**이번에는 수정본을 반영하고 `status`부터 시작한다.** 기존 실행을 Re-run하거나 `resume-reverse`, `cutover`를 실행하지 않는다. 각 작업을 **GitHub Actions → DB Failback → Run workflow → main**에서 새로 시작한다.

- `49001737961-1`의 첫 검증은 통과했다. `sol-failback-49002067353-1` 스냅샷이 준비된 후 `backup`에서 로그가 `mysql-bin-changelog.000484:545 → .000486:877`로 바뀌었다. 이 시점에 이전 RDS의 `soldining` 행·스키마 해시는 검토 시점과 같았다. `.000485:4`는 검사 시작점이다. 실제 이벤트 종류와 스냅샷이 원인인지는 이 로그로 알 수 없다.
- 이 실행은 덤프, RDS 쓰기 허용, `DROP DATABASE`, 역방향 복제 전에 멈췄다. 자동 Failover는 해제됐다. 기존 스냅샷을 보존한다. `49002067353-1`은 복원을 완료하지 못했으므로 Seed run ID로 사용할 수 없다. 현재 상태는 아래 1단계에서 다시 확인한다.
- 새 `review`를 **시작하기 전에** `status` 출력의 `Review 49001737961-1` 아래 이벤트를 확인한다. 이전 기록과 로그가 남아 있고 RDS에 접속할 수 있으면 파일을 최대 4개, 각 파일에서 최대 16개 이벤트만 출력한다. `Table_map [soldining]`, 쓰기 또는 출처를 모르는 이벤트가 보이면 기존 RDS에만 있던 거래와 DB 변경 이력을 확인한다. 로그가 누락됐거나 표본에 이벤트가 없으면 다른 감사 기록이나 백업과 대조한다. 고객 데이터와 SQL 원문을 Actions 로그에 붙여 넣지 않는다.
- 기존 ID에는 새 스냅샷 검증 정보가 없다. 상태와 거래 내역을 확인한 뒤 표의 **2단계부터 새 Review ID를 발급**받는다. 검토 도중에는 EC2에서 쓰기를 계속한다. 이전 검토 기록은 EC2의 `/opt/sol-mysql/failback-reviews/before-<새 Review ID>/`에 보관한다.

## 1. 변경 적용과 현재 상태 확인

- 관리자 승인 절차를 제거한 직전 배포본(`soldesk-infra-failback-manual.zip`)을 기준으로 했다. 저장소 루트에 패치를 놓고 `git apply --check soldesk-failback-snapshot.patch`가 성공하면 `git apply soldesk-failback-snapshot.patch`를 실행한다. 또는 전체 ZIP에서 `.github/workflows/db-failback.yml`, `db/run-failback.sh`, `db/failback-mysql.sh`와 변경된 테스트 및 이 문서를 반영한다. 별도로 수정한 파일은 덮어쓰기 전에 차이를 확인한다.
- 워크플로는 `main`의 코드를 사용한다. 이번 수정에 Terraform apply, `db-init`, EC2 재생성은 필요 없다. `AWS_AUTO_DEPLOY=true`이면 DB 파일을 main에 반영할 때 인프라 CD도 시작될 수 있다. EC2_PRIMARY에서 기존 NORMAL 보호 검사가 배포를 차단하는 것은 정상이다. 보호 검사를 우회하지 않는다.
- DB 상태는 `EC2_PRIMARY`, 앱 Secret은 EC2용, EC2는 `server_id=2002`, `read_only=0`, `super_read_only=0`, 복제 채널 없음이 기준이다. `promotion-started`와 `primary-promoted`가 있어야 한다. 이번 실패 직후에는 RDS가 복구 보안 그룹으로 격리되고 `read_only=1`이며 복제 채널이 없어야 한다. RDS가 정지해 있으면 `status`에 EC2 정보만 나올 수 있다. 상태가 예상과 다르면 마지막 SSM 명령과 실제 쓰기 경로부터 확인한다.
- `failback-prepare-started`, `failback-reverse-ready`, `failback-fenced` 중 하나라도 있거나 SSM 명령이 아직 실행 중이면 새 검토·복원을 중단하고 아래 중단 대응표를 본다. 기존 `failback-review-ready`만 남은 경우에는 검토를 갱신할 수 있다.

## 2. GitHub Actions 입력값

DB Failback에서 작업별로 새 실행을 만든다. 표에서 ‘비움’은 입력하지 않는 값이다. `rds_data_reviewed`는 실제 대조를 마친 뒤 `prepare`에서만 체크한다.

| 순서 | operation | confirm_failback | approved_run_id | rds_data_reviewed | 확인할 결과 |
|---|---|---|---|---|---|
| 1 | `status` | 비움 | 비움 | 해제 | 위의 EC2 상태와 진행 중인 작업 확인 |
| 2 | `review` | 비움 | 비움 | 해제 | 격리·읽기 전용 확인 → 스냅샷 생성 → 전후 해시 일치 확인 → 새 Review ID와 스냅샷 이름 기록 |
| 3 | `verify-review` | 비움 | 새 Review ID | 해제 | 해당 스냅샷과 검토 기준 재확인. 새 스냅샷 생성이나 데이터 변경 없음 |
| 4 | `prepare` | `PREPARE` | 같은 Review ID | 체크 | 기존 스냅샷 검증, 양쪽 덤프 후 RDS의 `soldining` 교체, EC2 → RDS 복제 시작. 성공한 실행의 Seed run ID 기록 |
| 5 | `status` | 비움 | 비움 | 해제 | `EC2_PRIMARY`, RDS 읽기 전용, `failback-reverse-ready` 및 RDS 복제 상태 확인 |
| 6 | `cutover` | `FAILBACK` | **Seed run ID** | 해제 | EC2 쓰기 중지, 최종 비교, 정방향 복제와 NORMAL 확인 |
| 7 | `status` | 비움 | 비움 | 해제 | `NORMAL`, RDS 쓰기 가능, EC2 읽기 전용, RDS → EC2 복제, WAS 준비 상태와 새 예약 확인 |

**4단계에서 격리된 기존 RDS의 `soldining` 데이터베이스를 삭제하고 EC2 덤프로 다시 만든다.** 기존 RDS에만 남은 예약·메뉴·식당·신청 내역을 먼저 확인하고 보존 또는 반영한다. 검토 지문은 검토 이후 RDS 내용이 유지됐는지 검사한다. EC2로 옮기지 못한 과거 거래까지 확인해 주지는 않는다. 특히 unplanned 전환에서는 유실 범위가 불명확할 수 있다.

- `prepare`, `resume-reverse`, `cutover`는 워크플로 실행 권한이 있는 사용자가 직접 실행한다. 별도 검토자나 GitHub Environment 설정이 필요 없다. 기존 환경을 삭제할 필요도 없다. `approved_run_id`는 기존 입력명이며 DB에 기록된 검토 또는 복원 실행 ID를 대조하는 용도다.
- 성공한 Failover 뒤 자동 검토가 켜져 있으면 해당 `review`도 수동 유형의 RDS 스냅샷을 한 개 만든다. 스냅샷은 자동 삭제되지 않으며 보관 요금이 발생할 수 있다. 새 `review`를 반복하기 전에 기존 실행의 성공 여부를 확인한다. `prepare` 뒤에도 EC2가 Primary이며 자동 Failover는 해제 상태다. `cutover` 동안에는 앱 요청이 일시 실패할 수 있다. 정상 복귀 후 자동 Failover는 기존 동의 변수와 토큰이 갖춰진 경우에만 다시 활성화된다.
- 5단계에서 RDS의 `Replica_IO_Running`과 `Replica_SQL_Running`이 모두 `Yes`, `Last_IO_Errno`와 `Last_SQL_Errno`가 모두 0이고 `Seconds_Behind_Source`가 안정적으로 0인지 확인한 뒤 6단계를 진행한다. `Replicate_Wild_Do_Table`은 `soldining.%`여야 한다. 역방향 RDS 외부 소스는 기존 설정처럼 TLS 암호화만 사용하며 EC2 서버 인증서 신원 검증은 켜져 있지 않다. 정방향은 서버 인증서까지 검증한다.

## 3. 오류 판정과 중단 대응

`review`에서 격리된 기존 RDS가 읽기 전용인지 확인하고 `soldining`의 스키마와 행을 SHA-256으로 기록한다. `sol-failback-review-<Review ID>` 스냅샷이 `available` 상태가 되면 같은 RDS인지 확인하고, 다시 계산한 해시가 같을 때 스냅샷 이후의 binlog 좌표로 검토 기록을 남긴다. 스냅샷 전후에 값이 바뀌었다가 원복된 거래는 두 해시만으로 구별할 수 없다. 이 절차로 이전 RDS에만 남은 거래가 EC2에 자동 반영되지는 않는다.

`prepare`는 새 스냅샷을 만들지 않는다. 기존 스냅샷의 상태, 원본 RDS 리소스 ID, ARN, 생성 시각을 확인한다. 검토 이후에는 ID, RDS UUID, 스키마와 행의 해시를 다시 대조한다. 로그 파일이 바뀌면 `SHOW BINLOG EVENTS`로 검토 위치부터 새 파일의 끝까지 `Rotate`, `Format_desc`, `Previous_gtids`가 정확히 이어지는 경우만 허용한다. 검토 이후의 거래는 최종 내용이 같아도 차단한다. 따라서 검토가 끝난 뒤 추가로 발생한 DB 작업도 확인이 필요하다.

| 상황 | 조치 |
|---|---|
| `Legacy review` 또는 스냅샷 정보 없음 | 이전 버전의 검토를 재사용할 수 없다. 상태와 기존 RDS 데이터를 확인한 뒤 새 `review`를 실행한다. |
| `soldining changed during snapshot` | 스냅샷 구간에 데이터 또는 스키마가 달라졌다. 기존 RDS 쓰기 경로와 권한을 확인하고 변경분을 보존한다. 검토는 완료되지 않았다. |
| 스냅샷 누락, 원본 불일치 또는 `Snapshot identity changed` | 접근 권한과 스냅샷의 원본·생성 시각을 확인한다. 다른 스냅샷 이름이나 이전 Review ID를 임의로 넣지 않는다. |
| `Cannot prove rotation only` / 지문 불일치 | 다시 `status`로 이벤트를 확인하고 로그 보관 기간, 조회 권한, 이전 RDS 쓰기·DDL 이력을 확인한다. 파일 누락, 알 수 없는 이벤트, 같은 파일 내 위치 변경, 32회 초과 교체도 차단된다. 필요한 거래를 보존하고 재검토한다. |
| 스냅샷 또는 덤프 실패 | 진행 중인 SSM 명령, RDS 읽기 전용, EC2 디스크 여유와 binlog 보관을 점검한다. 실패한 덤프는 자동 복원하지 않는다. |
| `seed` 도중 실패 또는 `UNCONFIRMED` | 복구 보안 그룹을 유지하고 RDS의 실제 `@@read_only`를 확인한다. 컨트롤러는 오류 시 읽기 전용 복구를 시도하지만 강제 종료·AWS 인증 만료 시 보장되지 않는다. 부분 복원을 의심하면 스냅샷과 `/opt/sol-mysql/failback-runs/<Seed ID>/`를 보존한다. |
| 복원 완료 후 역방향 시작만 중단 | `EC2_PRIMARY`와 원본 Seed ID, 외부 소스와 체크포인트를 확인한다. `resume-reverse`의 `confirm_failback`에 원본 Seed ID를 입력하고 `approved_run_id`는 비우고 체크를 해제한 뒤 수동 실행한다. 이미 `failback-reverse-ready`가 있으면 상태를 확인한다. |
| `FAILING_BACK` 또는 `failback-fenced` | 자동 재시도를 멈추고 두 DB 쓰기 상태, 마지막 복제 좌표, 앱 라우팅, 마지막 SSM 명령을 확인한다. 임의로 마커 삭제, NORMAL 강제 설정, 양쪽 쓰기 허용을 하지 않는다. |

덤프와 스냅샷은 보관 비용과 개인정보를 포함할 수 있다. 검증을 마친 뒤 팀의 보존 기준에 따라 관리한다. 작은 EC2에서는 덤프 공간과 지문 계산 시간, AWS 역할 세션 만료 시간을 미리 확인한다.

## 4. AWS 접속 없이 검증하기

자동화·검토·컨트롤러·정합성 테스트 41개와 로컬 MySQL 8.4 두 대를 이용한 통합 테스트가 통과했다. 보고된 좌표에서 진단 메시지와 검토 시작 위치를 모의 검증했다. 통합 테스트에서는 스냅샷 구간에 두 번의 로그 교체와 다른 DB의 변경을 발생시켰다. 업무 데이터 변경 시 검토가 중단됐고, 검토 이후 값을 원복한 거래도 차단됐다. 정상 경로는 역방향 복제와 정방향 복귀까지 확인했다.

AWS와 Terraform 명령은 모의 처리했다. 실제 GitHub Actions, RDS 스냅샷 생성, SSM 전송, 운영 DB 검증은 수행하지 않았다.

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
