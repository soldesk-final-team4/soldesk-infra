# 솔다이닝 · SOL Dining

**특별한 식사를 만나는 순간**

6인 교육 프로젝트용 식당 검색·예약 서비스. 기존 TablePick 소스의 Nginx/HTML/CSS/JavaScript 및 Flask 구조와 Cognito 인증을 유지하고, MySQL, 사업자 입점 신청, 관리자 승인 및 S3 이미지 저장을 추가했습니다.

## 1. 로컬 실행 (AWS 계정 없이)

Docker Desktop이 실행된 상태에서 기존 soldesk-infra 작업 브랜치에 ZIP의 web/ 및 was/를 병합한 후 VS Code Dev Container에서 실행합니다. 기존 파일을 덮어쓰기 전에 변경사항을 확인하세요. 이전 Compose를 실행 중이면 포트 충돌을 피하도록 이전 프로젝트 폴더에서 `docker compose down`을 먼저 실행합니다. 기존 데이터를 지우는 `-v`는 붙이지 마세요.

```bash
cd was
cp .env.example .env
docker compose up --build -d
docker compose ps
docker compose logs init was
```

브라우저: http://localhost:8080/

MySQL 8.4, Flask/Gunicorn, Nginx 컨테이너가 실행됩니다. `init` 컨테이너가 스키마를 만들고 가상 식당 데이터를 등록한 뒤 종료되는 것은 정상입니다. 로컬 데모는 S3 대신 `demo-images` Docker 볼륨에 사진을 저장합니다. 승인 전 임시 사진은 MySQL 신청 레코드 안에 저장됩니다. 데모 모드는 AWS나 외부 공개 서버에서 절대 사용하지 마세요.

### 데모 시나리오

1. 상단에서 **식당사업자 (미등록)** 로그인 → 사업자 센터.
2. 식당명, 지역, 음식 종류, 주소, 소개, 음식명·가격·사진을 입력합니다. 음식 사진은 JPG/PNG/WebP, 파일당 2MB 이하, 최대 10개 메뉴입니다.
3. 관리자에게 등록 요청 보내기 → 승인 대기 화면. 일반회원 검색에는 아직 표시되지 않습니다.
4. 로그아웃 → **관리자** 로그인 → 관리자 센터 → 승인 대기 목록 → 검토하기. 사진/가격 확인 후 승인 또는 반려합니다.
5. 승인 후 일반회원으로 로그인 → 신규 식당 검색 → 메뉴 사진 확인 → 미래 날짜/시간으로 예약 신청.
6. **식당사업자 (미등록)** 데모 계정으로 다시 로그인(계정명은 그대로이나 실제 등록 상태로 화면 전환) → 사업자 센터 → 예약 승인 또는 취소.
7. 일반회원 → 내 예약에서 예약 상태 확인 및 취소.
8. 기존 식당 예약을 테스트하려면 **식당사업자 (등록 완료)** 계정을 이용합니다.

반려를 선택하면 사유를 입력해야 하며, 사업자는 사진과 정보를 다시 등록할 수 있습니다. 신규 등록은 사업자당 식당 1개로 제한했습니다(기존 데모 계정의 가상 식당 여러 개는 유지).

종료: `docker compose down` (데이터 유지). 완전 초기화가 의도된 경우에만 `docker compose down -v` (MySQL 및 로컬 이미지 삭제).

## 2. 역할과 데이터 흐름

| 기능 | 비로그인 | MEMBER | OWNER | ADMIN |
|---|---|---|---|---|
| 승인 식당 검색 및 메뉴 조회 | O | O | O | O |
| 예약/내 예약 조회 및 취소 | X | O | X | X |
| 식당 신청 및 신청 상태 조회 | X | X | O | X |
| 자기 식당 예약 조회/승인/취소 | X | X | O | X |
| 식당 등록 요청 검토/승인/반려 | X | X | X | O |

여러 그룹이 할당되면 권한은 합집합입니다. Cognito JWT의 서명, 발급자, 만료, 토큰 유형, client ID 및 그룹을 WAS에서 검증합니다. OWNER는 본인 식당, MEMBER는 본인 예약에만 접근할 수 있습니다. 관리자 기능은 입점 심사만 포함합니다.

```
OWNER → Flask → MySQL restaurant_requests (대기 정보 + 임시 사진)
ADMIN → Flask → S3 private bucket / approved/<submission_key>/<index>.jpg
             → MySQL restaurants + menus (S3 object key) + 신청 승인 상태
MEMBER → Nginx → Flask → MySQL (승인된 식당만)
                       → S3 GetObject (사진 반환)
```

- 미승인 식당은 운영 테이블에 존재하지 않으며 S3에 사진을 전송하지 않습니다. 신청 정보와 사진은 MySQL의 `restaurant_requests.payload` JSON에 임시 저장합니다. 최대 10개 사진, 사진당 2MB 입력 제한 및 JPEG 재인코딩(최대 1200px, 700KiB)을 적용합니다. 승인 또는 반려 시 임시 사진 데이터를 제거합니다.
- 승인 요청은 MySQL `SELECT ... FOR UPDATE`로 직렬화하고, 각 신청마다 고유 저장 키를 부여합니다. S3 업로드 실패 시 DB 승인 트랜잭션을 롤백해 재시도할 수 있습니다. S3와 MySQL은 단일 분산 트랜잭션이 아니므로 S3 업로드 후 DB commit 실패 시 미참조 객체가 남을 수 있습니다. 동일 신청 재시도는 같은 키를 사용합니다. 운영 시 정기적으로 DB `menus.image_key`에 없는 오래된 객체를 확인 후 정리하세요(자동 삭제 미구현). 반려 후에도 이전 실패 과정에서 올라간 파일은 남을 수 있습니다. 직접 공개하지 않은 이미지 파일은 서비스 API에서 조회할 수 없습니다.
- 이미지 원본 파일명이나 경로는 저장 키에 사용하지 않습니다. 관리자 미리보기는 인증된 API에서만 반환합니다. 승인 이미지 URL은 `/api/images/menu/<id>`이며 WAS를 통해 전달합니다. S3 bucket을 public으로 변경할 필요가 없습니다.

## 3. DB: MySQL / AWS RDS 연결

기존 PostgreSQL 드라이버를 PyMySQL로 바꾸었고 로컬 DB는 `mysql:8.4`입니다. RDS MySQL은 지원되는 8.x 버전을 선택합니다. 무료 플랜에서 허용되는 DB 엔진/클래스/가용성 옵션은 계정에서 확인해야 합니다. 이 ZIP은 애플리케이션 소스이며 RDS Terraform 모듈, EC2 MySQL 복제 또는 Failover 구축을 자동으로 변경하지 않습니다.

기존 `infra/aws/modules/rds` Terraform에서 PostgreSQL → MySQL로 변경 시 `engine = "mysql"`, 지원되는 `engine_version`, MySQL용 parameter group, `port = 3306`, DB명 `soldining`을 검토하세요. 엔진 변경으로 RDS 교체가 필요할 수 있으므로 기존 DB가 있다면 백업과 마이그레이션 계획을 먼저 검토합니다. 기존 PostgreSQL 데이터는 자동 이전되지 않습니다. 보안 그룹은 WAS → RDS TCP 3306만 허용하는 것을 권장합니다.

### RDS용 접속정보

RDS에 `soldining` 데이터베이스와 전용 DB 사용자(예: `soldining_app`)를 만들고, 앱 접속 Secret을 Secrets Manager에 등록합니다. 예시 값만 있으며 실제 비밀번호는 Git에 등록하지 마세요.

```json
{"host":"YOUR_RDS_MYSQL_ENDPOINT","port":3306,"dbname":"soldining","username":"soldining_app","password":"YOUR_DB_PASSWORD"}
```

`was/db_config.py`는 로컬에서는 `DATABASE_URL`, AWS에서는 `DB_SECRET_ARN`으로 접속 정보를 조회합니다. AWS 배포 시 `DATABASE_URL`을 제거하세요. `DB_HOST`, `DB_NAME`을 별도로 지정하면 Secret의 host/dbname보다 우선합니다. RDS 자동 관리 마스터 Secret은 앱 계정용 Secret이 아니므로 별도 계정을 생성하세요. RDS CA bundle을 WAS 컨테이너에 마운트하고 `DB_SSL_CA`를 지정하면 인증서와 호스트 이름을 검증합니다. CA 공식 다운로드: https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem

DB 스키마는 `flask --app app init-db`로 1회 초기화합니다. AWS에서는 관리용 초기화 Job을 사용하고, 필요한 DDL 권한이 있는 DB 자격증명을 사용하세요. 이후 WAS에는 SELECT/INSERT/UPDATE/DELETE 등 필요한 DML 권한만 부여하는 것이 좋습니다. `create_all`은 기존 테이블을 자동 마이그레이션하지 않습니다. 기존 MySQL 스키마가 있다면 별도 ALTER/migration이 필요합니다. Secret은 프로세스 시작 시 읽으므로 변경 시 WAS 롤링 재시작이 필요합니다.

## 4. AWS S3 이미지 저장

1. AWS S3에 이미지 전용 bucket을 생성(예: `soldesk-dining-images-<계정별고유값>`). Terraform State bucket과 분리합니다.
2. 서울 리전, Block Public Access 전체 활성화, Bucket owner enforced, SSE-S3 설정을 권장합니다.
3. `S3_IMAGE_BUCKET` 환경변수에 실제 이름을 설정합니다.
4. WAS Pod의 Pod Identity/IRSA Role에 `was/deployment/was-iam-policy.json`의 권한을 부여합니다. `YOUR_IMAGE_BUCKET`, `YOUR_APPLICATION_DB_SECRET_ARN`을 바꿉니다. SSE-KMS 사용 시 KMS 권한 및 코드 변경도 필요합니다(현재 업로드는 SSE-S3를 지정).
5. WAS가 S3, Secrets Manager, Cognito JWKS HTTPS endpoint에 접근할 수 있도록 기존 NAT 또는 필요한 VPC endpoint/네트워크를 구성합니다. AWS Access Key를 이미지나 Git에 넣지 않습니다.
6. EKS의 Nginx/ALB 업로드 제한을 확인합니다. 제공 Nginx/Flask는 최대 24MiB이며 승인 작업 타임아웃은 Nginx/Gunicorn 120초입니다. ALB idle timeout도 필요한 경우 검토합니다.

S3 저장·요청, Secrets Manager 및 네트워크 비용이 발생할 수 있습니다. AWS 무료 플랜이라고 무조건 0원은 아닙니다.

## 5. AWS Cognito 연동

기존 `was/cognito/post_confirmation.py`는 신규 가입자를 MEMBER로 배정합니다. Lambda IAM Role에 해당 User Pool의 `cognito-idp:AdminAddUserToGroup` 권한이 필요합니다. OWNER/ADMIN은 검증된 사용자에게 운영자가 수동 배정합니다. OWNER/ADMIN으로 역할을 전환할 때 MEMBER를 제거해야 하는 정책이라면 그룹도 수정하세요. 그룹 변경 후 로그아웃/재로그인하여 새 토큰을 받습니다.

- User Pool Groups: MEMBER, OWNER, ADMIN
- App Client: public client, client secret 없음, Authorization Code + PKCE, scope `openid email profile`
- Managed Login domain: `https://...amazoncognito.com` 또는 커스텀 도메인
- Callback/sign-out: `http://localhost:8080/` (로컬 테스트), `https://<실제서비스도메인>/` (AWS)
- AWS 환경: `DEMO_MODE=false`, `COGNITO_REGION`, `COGNITO_USER_POOL_ID`, `COGNITO_CLIENT_ID`, `COGNITO_DOMAIN` 설정. HTTPS 필요.

`was/deployment/was-env.example.yaml`은 기존 WAS Deployment에 병합하는 환경변수 예시이며 완성된 Manifest가 아닙니다. Nginx는 `was:8000`을 가리키므로 Kubernetes WAS Service가 같은 Namespace에서 `was` 이름으로 포트 8000을 노출하도록 확인하세요.

## 6. 테이블 / API

| 테이블 | 역할 |
|---|---|
| restaurant_requests | 승인 전 신청 정보/사진, 상태, 심사자, 심사 시간, 승인 식당 ID |
| restaurants | 승인된 식당 (owner_sub) |
| menus | 음식명·가격·설명 및 S3 image_key |
| reservations | 회원 sub, 식당/메뉴, 날짜·시간·인원, 단가, 상태 |

| Method | Path | 권한 |
|---|---|---|
| GET | /api/config, /api/health, /api/ready | Public |
| GET | /api/me | 로그인 |
| GET | /api/restaurants, /api/restaurants/{id} | Public |
| GET | /api/images/menu/{id} | Public (승인된 메뉴만) |
| POST | /api/reservations | MEMBER |
| GET | /api/reservations/me | MEMBER |
| POST | /api/reservations/{id}/cancel | MEMBER |
| GET | /api/owner/restaurants | OWNER |
| GET | /api/owner/registration | OWNER |
| POST | /api/owner/restaurants | OWNER (multipart: payload JSON, image_0 ... image_n) |
| GET | /api/owner/reservations | OWNER |
| POST | /api/owner/reservations/{id}/status | OWNER |
| GET | /api/admin/registrations?status=PENDING | ADMIN |
| GET | /api/admin/registrations/{id} | ADMIN |
| POST | /api/admin/registrations/{id}/status | ADMIN (status, reason, submission_key) |

## 7. 기존 GitHub / EKS에 통합

이 통합 ZIP은 `web/`, `was/`만 포함합니다. 기존 soldesk-infra 루트에 병합하고 `.github/workflows/`, `infra/`, `k8s/` 및 기존 루트 테스트/문서는 덮어쓰지 않습니다. `was/compose.yaml`은 로컬 전용이며 WEB 빌드 경로는 `../web`, WAS 빌드 경로는 `.`입니다. `.env`는 `was/`에 생성하며 Git에 등록하지 않습니다. 기존 루트 `.gitignore`는 유지하고 `git check-ignore was/.env`로 확인하세요. `was/deployment/`는 참고용 설정이고 자동 배포되는 매니페스트가 아닙니다. `was/cognito/post_confirmation.py`는 Lambda로 별도 패키징/배포해야 합니다. 기존 ECR soldesk-web/soldesk-was 이미지명은 유지 가능합니다. 기존 app Workflow가 `web/`, `was/` 빌드 컨텍스트를 사용하는지, 기존 WAS 서비스 이름/포트 및 health probe가 맞는지 확인하세요. 기존 PostgreSQL 기반 테스트/환경변수는 새 소스와 호환되지 않을 수 있으므로 별도 검토하세요. AWS 인프라 및 WAS 환경 설정이 완료되기 전 main에 병합하지 않습니다.

## 8. 검증 및 알려진 제한

```bash
cd was
python -m pip install -r requirements.txt pytest
python -m pytest -q tests
```

테스트는 기본적으로 SQLite 메모리 DB 및 임시 디렉터리로 실행합니다. 실제 MySQL 테스트는 별도 빈 `soldining_test` DB를 준비한 후 `TEST_DATABASE_URL=mysql+pymysql://.../soldining_test`로 실행할 수 있습니다. 테스트 과정에서 해당 테스트 DB의 테이블을 삭제/생성하므로 실제 서비스 DB를 사용하지 마세요. 실제 S3/Cognito/RDS/EKS 연동, Docker 실행은 배포 환경에서 직접 확인해야 합니다.

검증 환경에 Flask/PyMySQL/Docker가 없어 전체 API 테스트는 실행하지 못했습니다. Python/JS 문법, YAML/JSON 및 ZIP 구조 검사와 이미지 정규화/로컬 스토리지 단위 검사, S3 SDK 요청 모의 검사를 진행했습니다. 실제 AWS S3 연결은 검증하지 않았습니다. 좌석 수 제어, 중복 예약 방지, 예약 완료 알림, 식당 수정/삭제 및 S3 미참조 객체 자동 정리, PostgreSQL 기존 데이터 이전은 이번 범위에 포함되지 않습니다.
