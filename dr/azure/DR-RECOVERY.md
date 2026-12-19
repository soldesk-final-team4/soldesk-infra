# AWS RDS → Azure MySQL 장애 복구

이 문서의 절차는 클라우드에 적용하기 위한 순서입니다. 출력 예시는 운영 검증 결과를 뜻하지 않습니다.

## 수동 앱 배포에서 AWS_NODE가 NeedsLogin인 경우

1. 지금 실행 중인 인프라를 유지합니다. AWS에 로그인된 VS Code의 저장소 루트에서 `bash dr/azure/dr.sh repair-router`를 실행하거나 Azure DR Replication의 **repair-router**를 선택합니다. 이 작업은 AWS만 사용합니다. 양쪽을 함께 확인할 때는 **repair-network**를 선택합니다. 앱 배포 자체에도 양쪽 복구와 점검이 포함되어 있어 정상 시 따로 실행할 필요가 없습니다.
2. GitHub Actions에서 새 커밋의 **Azure DR Application Deployment → Run workflow**를 실행합니다. 과거 실행의 Re-run은 이전 커밋을 사용합니다. 배포는 현재 배스천 등록과 태그, 광고 대역, Azure에서 선택된 라우터, SG 및 TCP 검증을 통과해야 진행합니다. 성공 표시는 SOL_ROUTER_OK, SOL_DR_TAILSCALE_RDS_TCP_SUCCESS, SOL_PATH_CHECK=PASS입니다. 복제 및 DNS 전환은 별도 검증 대상입니다.
3. AWS 로그인에 실패하면 아래 표에서 첫 번째 실패 코드를 확인하세요. AWS 키는 서울 리전 Secrets Manager의 `soldesk/tailscale/aws-router-auth-key`입니다. Tailscale의 같은 tailnet에서 발급한 Reusable, Pre-approved, `tag:sol-aws-router` 전용 키를 사용합니다. 새로 저장할 때는 EC2 최초 부팅 스크립트도 읽을 수 있도록 **일반 텍스트에 키 값만** 저장합니다. 자동 복구 단계에서는 단일 auth_key 필드가 있는 JSON도 지원합니다. 코드나 GitHub 로그에 키를 붙여넣지 마세요.

| 로그에서 SOL_ROUTER_ 뒤에 붙는 코드 | 확인하거나 조치할 내용 |
| --- | --- |
| SECRET_MISSING, SECRET_FORMAT | 위 이름과 리전, 키 값 형식을 확인하고 생성 또는 수정합니다. |
| SECRET_ACCESS_DENIED, INSTANCE_CREDENTIALS | 현재 배스천의 인스턴스 프로파일과 infra/aws/bastion-tailscale.tf의 GetSecretValue 권한이 실제 적용됐는지 확인합니다. GitHub OIDC 역할에 키 읽기 권한을 추가할 필요는 없습니다. |
| SECRET_KMS_DENIED, SECRET_ENDPOINT_UNREACHABLE | 해당 KMS 키의 복호화 권한 또는 Secrets Manager 엔드포인트 연결을 확인합니다. |
| KEY_REJECTED, TAG_DENIED, LOGIN_FAILED | 키 만료, 재사용 허용, 태그 소유권, Tailscale 제어 서버로의 연결을 확인합니다. 만료 또는 폐기된 키는 교체합니다. |
| DEVICE_APPROVAL_REQUIRED, IDENTITY_UNEXPECTED | 현재 기기의 승인 상태와 태그를 확인합니다. 다른 장치를 강제로 로그아웃하거나 삭제하지 않습니다. |

기기 등록 이후에도 라우트 승인은 별도입니다. 두 AWS 경로의 자동 승인과 Azure 접근 정책을 아래 절차대로 설정합니다. 타이머는 3분마다 점검하지만 누락된 비밀 값이나 거부된 권한을 생성하지 않습니다.

## 매일 destroy / apply 하는 환경

**한 번만 설정할 사항**

- Tailscale 관리자 콘솔에서 두 라우터 태그의 소유자를 확인합니다. [정책 조각](tailscale-policy.fragment.json)의 autoApprovers.routes와 grants 항목을 기존 정책에 병합합니다. 정책 전체를 교체하지 마세요. 기본 태그와 다르면 양쪽 설정에서 같은 태그를 사용하세요. 자동 승인 범위에는 지정한 대역 안의 더 구체적인 경로도 포함될 수 있으므로 라우터 태그 발급 권한은 제한합니다.
- 장치 등록 승인, 서브넷 경로 승인, 포트 접근 권한은 각각 별개입니다. 이미 광고 중인 경로가 미승인이라면 Machines에서 **현재 장치**의 Edit route settings를 확인하세요. 오래된 /32가 현재 DB 주소와 일치하면 소유자와 사용 여부를 검토한 후 해당 광고만 해제합니다. 코드는 다른 장치를 삭제하지 않습니다.
- AWS와 Azure 인증 키는 각각 재사용 가능하고 장치 등록이 사전 승인된 전용 태그 키를 씁니다. 두 Secret은 일일 삭제 대상에서 분리하고 만료 전에 교체합니다. 이전 장치 이름이나 Tailscale IP를 설정값으로 고정하지 않습니다.
- 선택 사항인 GitHub Actions Secret TS_ROUTES_READ_TOKEN을 설정하면 현재 배스천의 Tailscale API enabledRoutes를 조회합니다. 장치 경로 읽기 권한만 사용합니다. 등록용 auth key를 이 값에 넣지 마세요. 미설정 시 ALLOWED_IP_OBSERVED는 로컬에서 관측한 경로이고 UNVERIFIED는 확인 불가입니다.
- Route 53 상태 확인도 매일 재생성한다면 ci-access의 기존 고정 health check ID 정책만으로는 부족할 수 있습니다. 실제 실행 역할의 상태 확인 생성·삭제 및 해당 A 레코드 삭제 권한을 점검하세요. 이 네트워크 패치는 IAM 권한을 넓히지 않습니다.

**매일 실행 순서**

1. Azure Infrastructure CI/CD의 apply로 VM, DB, 게이트웨이와 Key Vault 접근 규칙을 만듭니다. RDS가 아직 없으면 네트워크 준비를 보류합니다.
2. AWS Infrastructure CI/CD의 apply가 끝나면 기존 sync-rds 작업이 새 RDS /32 및 NSG를 갱신합니다. 새 prepare-dr 단계는 sync-rds 성공 후 또는 이미 RDS가 있는 Azure apply 후에 실행됩니다. plan, destroy, sync-rds-plan에서는 라우터를 변경하지 않습니다. Azure VM이 없으면 Azure apply를 완료한 뒤 sync-rds를 재실행합니다.
3. prepare-dr은 현재 라우터를 다시 찾고 VM 에이전트와 SSM을 기다린 뒤 repair-network와 check-network를 실행합니다. 이미 생성된 환경에서는 Azure DR Replication → check-network로 먼저 확인하고 필요 시 repair-network를 실행합니다.
4. 네트워크 검증 성공 후 공개 저장소의 Actions 변수 AZURE_DR_BOOTSTRAP_EMPTY가 true인 경우에만 자동으로 bootstrap-empty를 실행합니다. 아래의 DB 비밀 값과 관리자 권한을 먼저 준비합니다. 기본값은 꺼짐입니다. 수동으로는 Azure DR Replication → bootstrap-empty를 선택합니다. 기존 채널은 검증만 합니다. 한쪽 DB만 교체되어 원본 UUID가 다르거나 대상이 비어 있지 않으면 자동 재초기화하지 않습니다.
5. 복제 검증 후 Azure DR Application Deployment를 실행합니다. DR Readiness Check로 확인한 뒤 사용합니다. 삭제 시에는 기존 확인 절차를 따르고 다른 배포와 겹치지 않게 합니다.

**실패 지점 확인**

- AWS_NODE의 state가 NeedsLogin이면 태그 키, IAM 및 배스천 서비스를 점검합니다. advertised=True인데 approval=NOT_ENABLED이면 현재 장치의 두 AWS 경로 승인을 확인합니다.
- Azure에서 AZURE_ACCEPT=True, AWS_PEER_ONLINE=True, AZURE_DEV=tailscale0, ROUTER=expected 및 AZURE_TCP_3306=PASS를 확인합니다. ROUTER=offline 또는 other이면 더 구체적인 구 경로를 점검합니다.
- INBOUND_3306_FROM_SNAT=BASTION_SG가 기대값입니다. NO_MATCH이면 현재 두 보안 그룹과 rds_from_bastion의 Terraform plan을 검토하세요. 인터넷 전체에 포트를 열지 마세요. 배스천 접속만 성공한다면 Tailscale grants, OS 전달 정책 및 SNAT를 확인합니다.
- AWS와 Azure 터미널이 분리돼 있으면 양쪽에 check_rds_path.py를 두고 AWS에서 python3 check_rds_path.py --aws-only 를 실행합니다. 출력된 RDS_IP와 AWS_NODE를 Azure 터미널의 python3 check_rds_path.py --azure-only <RDS_IP> --router-id <AWS_NODE> 에 대입합니다. 노드 ID가 없으면 먼저 배스천을 등록합니다.

## 현재 장애와 연결 경로

제공된 로그에서 AWS 배스천은 RDS에 연결되지만 Tailscale은 로그아웃 상태입니다. Azure VM의 table 52에는 AWS 경로가 남아 있어도 온라인 라우터가 없으면 전달되지 않습니다. 로그만으로 키 만료, IAM 거부, 미설치 서비스 중 어느 것이 로그아웃을 일으켰는지는 알 수 없습니다. 2490번 규칙은 Azure 내부 DB용이므로 유지합니다.

복제 연결은 Azure MySQL이 엽니다. DB 서브넷의 RDS /32 경로 → Azure VM → Tailscale → AWS 배스천에서 SNAT → RDS 3306 순으로 진행됩니다. 데이터는 RDS에서 Azure로 흐릅니다. 초기 복사와 검증은 관리 PC 또는 Actions에서 배스천을 통한 두 개의 SSM 터널로 수행합니다. Azure VM이 반대 방향 트래픽도 SNAT해야 합니다. 양쪽 DB의 TLS 인증서 검증에는 각각 실제 FQDN을 사용합니다.

## 먼저 확인할 항목

- AWS 계정 350353785437, 서울 리전, Azure 구독 06163644-fc25-4087-9e04-29dcb55e1d92, 리소스 그룹 soldesk-rg를 대상으로 합니다. 기존 AWS 내부 RDS → EC2 HA 구성은 유지합니다. 페일오버 상태가 NORMAL일 때 진행하세요. 백업을 확인하고 배포·스키마 변경·페일백·인프라 삭제와 동시에 실행하지 마세요.
- AWS Secrets Manager의 soldesk/tailscale/aws-router-auth-key와 Azure Key Vault sol-dr-kv의 sol-dr-tailscale-auth-key에 각 라우터의 유효한 재사용 가능 태그 키가 필요합니다. 키 값은 코드, user_data, 채팅, 명령행에 넣지 마세요. 배스천 IAM 역할과 Azure VM 관리 ID에 각각 해당 키 읽기 권한이 필요합니다.
- Tailscale에서 tag:sol-aws-router의 10.10.21.0/24와 10.10.22.0/24, tag:sol-azure-dr의 10.20.21.0/24 경로를 승인하세요. Azure VM 및 Azure DB 서브넷에서 RDS로, AWS 배스천에서 Azure DB로 TCP 3306을 허용하세요. 기존 정책에 병합하고, 현재 DB 목적지를 가로채는 오프라인 장비의 더 구체적인 /32 광고가 없는지 확인하세요. DB를 인터넷에 공개할 필요가 없습니다.
- 실행 주체는 EC2/RDS 조회, 대상 배스천 SSM SendCommand 및 결과 조회, SSM StartSession(AWS-StartPortForwardingSessionToRemoteHost), /soldesk/db/failover-state 조회, 대상 RDS 관리 Secret 읽기 권한이 필요합니다. Azure에서는 VM 조회 및 Run Command, MySQL·라우팅 정보 조회가 필요합니다. 운영자 로컬 실행으로도 가능합니다. 일반 CI 역할에 관리자 권한을 일괄 부여하지 마세요.
- 전용 RDS와 VNet 통합 비 HA Azure Flexible Server의 MySQL 8.4, soldining 단일 업무 DB, 네 개의 InnoDB 테이블을 전제로 합니다. RDS 백업과 ROW 로그가 필요합니다. 다른 DB가 함께 있는 원본은 별도 필터 검토가 필요합니다. Azure HA는 이 파일·위치 기반 절차의 대상이 아닙니다.

## 적용 순서

1. 긴급 복구는 AWS에 로그인한 VS Code 터미널에서 저장소 루트 기준으로 아래 명령을 실행합니다. 현재 실행 중인 SOL-bastion-EC2 한 대를 확인하고 기존 라우터 스크립트와 3분 점검 타이머를 설치합니다. EC2 교체나 재부팅은 하지 않습니다.

```bash
bash dr/azure/dr.sh repair-router
```

성공 표시는 SOL_ROUTER_OK입니다. 실패 시 SSM에서 systemctl status sol-aws-tailscale.timer 및 journalctl -u sol-aws-tailscale.service -n 50 --no-pager 를 확인하세요. 타이머가 활성 상태이면 oneshot 서비스는 실행 사이에 inactive가 정상입니다. 로그에 인증 링크나 비밀 값이 있으면 공유하지 마세요. 키가 만료되었다면 같은 태그의 새 키로 해당 Secret만 교체하세요.

2. Azure Infrastructure CI/CD의 sync-rds-plan에서 현재 RDS /32에 대한 경로 하나와 NSG 규칙 세 개만 검토한 뒤 sync-rds를 실행합니다. Azure VM NIC의 IP 전달 및 Key Vault APP 서브넷 허용도 필요합니다. Azure DR Replication의 repair-network 또는 아래 명령으로 두 라우터를 준비합니다. 1단계를 포함하므로 AWS와 Azure 모두 로그인돼 있다면 이 명령으로 바로 진행할 수 있습니다.

```bash
bash dr/azure/dr.sh repair-network
```

SOL_DR_TAILSCALE_RDS_TCP_SUCCESS는 VM에서 RDS까지의 연결 결과입니다. DB 자체 복제는 다음 단계에서 검증합니다.
라우터 설정 완료 후 Azure VM의 RDS 경로와 TCP 3306을 최대 300초 동안
15초 간격(각 시도 완료 후)으로 재확인합니다. ROUTE_PENDING/TCP_PENDING은
경로 전파 또는 연결 준비 중이라는 뜻이며, PASS가 없으면 작업을 실패 처리합니다.
이 대기는 라우터 재설치나 장비 삭제·DB 변경을 수행하지 않습니다.
후속 check-network의 현재 라우터·경로 승인·SG 검증을 통과해야 계속 진행합니다.


3. Azure MySQL은 기존 `soldeskadmin` 계정을 그대로 사용합니다. Key Vault의 `sol-dr-was-config`에 있는 `DB_USER`와 `DB_PASSWORD`를 사용하며 앱 사용자와 권한을 생성·수정·삭제하지 않습니다. 기존에 만들어진 조회 계정도 삭제하지 않습니다. 매일 재생성하는 Azure MySQL의 관리자 암호와 Key Vault 값은 일치해야 합니다. 복제 작업은 `AZURE_MYSQL_SERVER_NAME`과 `AZURE_MYSQL_ADMIN_PASSWORD`를 사용합니다. 빈 대상 초기화에는 RDS 복제 전용 `SOL_AZURE_REPL_PASSWORD`(16~32자 ASCII)가 추가로 필요합니다. 관리자 암호와 다른 값을 사용하세요.

```bash
# 기존 채널이 있는 경우 검증만 실행
bash dr/azure/dr.sh verify

# 비어 있는 신규 Azure 대상에만 최초 1회 실행
bash dr/azure/dr.sh bootstrap-empty
```

Azure DR Replication의 같은 이름 작업으로 대체할 수 있습니다. RDS의 binlog 보존 시간이 48시간보다 짧으면 48시간으로 조정합니다. 배스천 사설 IP에 한정한 soldining_dr_repl 계정을 확인하거나 없으면 만들고 일관된 스냅샷을 전송합니다. Azure의 mysql.az_replication_change_master와 mysql.az_replication_start로 TLS 복제를 구성합니다. 원본 UUID, SQL·IO 상태, 오류 번호, 지연 5초 이하, 원본 binlog 위치 반영을 확인합니다. 기존 채널은 재설정하지 않습니다. 복제 계정의 비밀번호는 SOL_AZURE_REPL_PASSWORD Secret에서만 읽습니다. 기존 동일 사용자라도 Host가 현재 배스천 IP와 다르면 별개의 MySQL 계정입니다. 기존 계정의 암호나 TLS 조건을 자동으로 변경하지 않으므로 정확한 Host의 계정이 이미 있으면 Secret 일치 여부와 TLS 설정을 확인하세요. 다른 Host의 계정을 삭제하거나 권한을 확대하지 않습니다.

대상이 비어 있지 않고 채널이 없거나 DDL 이후 중단된 경우 자동 삭제·덮어쓰기를 하지 않습니다. 백업 및 기존 채널의 원본·좌표를 확인하고 복구하거나 별도 빈 서버로 재구축하세요.

4. 같은 변경본으로 WEB/WAS 이미지를 빌드합니다. Azure DR Application Deployment에서 해당 커밋의 ECR 태그를 지정합니다. 앱은 /api/dr-ready가 200이어야 배포 확인에 성공합니다. 이전 이미지에는 계정 제한이 남아 있으므로 Application CI/CD에서 두 이미지를 빌드한 커밋의 전체 SHA를 사용하세요. /api/dr-ready는 Azure DB의 쓰기 제한 플래그와 복제 상태 및 네 테이블을 확인합니다. 실제 쓰기 권한을 시험하거나 변경하지 않습니다. 기존 이미지가 구동 중일 때는 DNS를 먼저 변경하지 마세요.

5. 관리자 관리 ci-access 단계의 IAM 정책 변경을 검토합니다. 새 권한은 soldeskdj.store A 레코드의 CREATE와 UPSERT입니다. AWS Infrastructure CI/CD의 dns-plan으로 이미 관리 중인 PRIMARY/SECONDARY 레코드와 상태 확인을 검토하고 dns-apply를 실행합니다. 기존 레코드의 Terraform 소유권이 누락된 경우 저장소의 DNS Import 절차를 먼저 검토합니다. 직접 CloudFront를 가리키는 aws-health 별칭은 평가를 끄고, 그 레코드를 가리키는 장애 조치용 루트 별칭은 평가를 켭니다.

6. DR Readiness Check 또는 bash dr/azure/check-dr-status.sh 로 DNS 정책, 양쪽 HTTPS, Azure Gateway IP, DB 조회와 복제를 확인합니다. 정상 시 AWS의 /api/ready 및 Azure의 /api/dr-ready가 200이어야 합니다. AWS가 실제로 끊긴 상황에서는 정상 복제를 요구하는 verify와 전체 점검은 실패할 수 있습니다.

## 전환과 복귀

Route 53은 30초 간격, 실패 기준 3회로 검사합니다. AWS가 비정상이고 Azure가 정상이면 Azure로 응답합니다. 실제 반영 시간은 분산 검사와 DNS 캐시에 따라 달라집니다. 양쪽이 모두 비정상이면 Route 53이 기본 레코드를 반환할 수 있습니다. AWS 복구 시 자동으로 기본 경로로 복귀합니다.

**데이터 분기 주의** — Azure 앱은 상시 기존 관리자 계정으로 동작합니다. 사용자별 Cognito 권한은 계속 적용됩니다. Azure에 직접 접속하거나 DNS 캐시가 남아 있으면 양쪽 DB에 동시 쓰기가 발생할 수 있습니다. Route 53은 DNS 응답만 변경하며 AWS 쓰기 차단, DB 승격, 복제 중단, 역복제를 수행하지 않습니다.

- AWS → Azure 단방향 복제입니다. Azure에서 받은 예약·수정 사항은 AWS로 돌아가지 않습니다. 장애 중에는 아직 전송되지 않은 AWS 변경도 있을 수 있습니다.
- 쓰기를 전환할 때 AWS 측 쓰기 차단과 복제 적용 위치를 먼저 확인합니다. Azure에서 변경이 발생하면 AWS가 다시 정상 판정을 받기 전에 양쪽 쓰기를 통제하고 차이를 대조·반영합니다. 자동 DNS 복귀가 그 작업을 기다려 주지 않습니다. 매일 destroy하기 전에도 보존할 Azure 데이터를 백업합니다.
- 배포 단계의 `/api/dr-ready`는 복제가 정상이거나 원본 연결 장애 시 수신 로그를 모두 적용한 상태를 요구합니다. 복제 채널 삭제 시 이 경로가 실패합니다. Cognito와 S3도 AWS 장애의 영향을 받을 수 있습니다.

RDS IP가 바뀌면 sync-rds-plan 및 sync-rds로 /32를 갱신하세요. 배스천 IP가 바뀌면 새 SNAT 주소에 맞는 복제 계정을 먼저 검토하세요. 라우터 재생성 시 repair-network를 다시 실행합니다. 이전 Tailscale 장비나 데이터는 자동 삭제하지 않습니다. 롤백 시 AWS 정상 여부를 확인하고 DNS 변경을 먼저 검토하세요.

## 검증 범위

실제 계정의 SSM·IAM, Azure 프로시저, Tailscale 승인, DNS 전환 및 복귀는 운영 환경에서 검증해야 합니다.

- [Azure Data-in replication 구성](https://learn.microsoft.com/en-us/azure/mysql/flexible-server/how-to-data-in-replication)
- [Azure Data-in replication 제약](https://learn.microsoft.com/en-us/azure/mysql/flexible-server/concepts-data-in-replication)
- [Route 53 장애 조치 별칭 규칙](https://docs.aws.amazon.com/Route53/latest/APIReference/API_ResourceRecordSet.html)
