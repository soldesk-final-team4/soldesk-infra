# AWS RDS → Azure MySQL 조회 전용 장애 복구

기준은 soldesk-final-team4/soldesk-infra 의 main 48c6631입니다. 이 문서의 절차는 클라우드에 적용하기 위한 순서입니다. 출력 예시는 운영 검증 결과를 뜻하지 않습니다.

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

3. AZURE_MYSQL_SERVER_NAME은 실제 Azure 서버 이름입니다. 로컬 기본값은 sol-dining-dr입니다. Azure 관리 암호 AZURE_MYSQL_ADMIN_PASSWORD, 별도의 SOL_AZURE_REPL_PASSWORD(16~32자 ASCII), AZURE_DR_READER_PASSWORD(16자 이상)를 준비합니다. 로컬에서는 숨김 입력을 사용하며 Actions에서는 같은 이름의 Secrets를 사용합니다. 두 신규 암호는 서로 다른 무작위 대소문자, 숫자, 특수문자를 조합하세요. Key Vault의 sol-dr-was-config에서 기존 다른 필드는 유지하고 DB_USER는 sol_dr_reader, DB_PASSWORD는 조회 계정 암호로 설정합니다. 관리 암호를 WAS에 넣지 마세요.

```bash
# 기존 채널이 있는 경우 검증만 실행
bash dr/azure/dr.sh verify

# 비어 있는 신규 Azure 대상에만 최초 1회 실행
bash dr/azure/dr.sh bootstrap-empty
```

Azure DR Replication의 같은 이름 작업으로 대체할 수 있습니다. RDS의 binlog 보존 시간이 48시간보다 짧으면 48시간으로 조정합니다. 배스천 사설 IP에 한정한 sol_azure_repl 계정을 만들고 일관된 스냅샷을 전송합니다. Azure의 mysql.az_replication_change_master와 mysql.az_replication_start로 TLS 복제를 구성합니다. 원본 UUID, SQL·IO 상태, 오류 번호, 지연 5초 이하, 원본 binlog 위치 반영을 확인한 후 조회 계정에 soldining SELECT 및 복제 상태 조회용 REPLICATION CLIENT만 부여합니다. 기존 채널은 재설정하지 않습니다.

대상이 비어 있지 않고 채널이 없거나 DDL 이후 중단된 경우 자동 삭제·덮어쓰기를 하지 않습니다. 백업 및 기존 채널의 원본·좌표를 확인하고 복구하거나 별도 빈 서버로 재구축하세요. 채널은 정상이나 조회 계정 생성 전 실패했다면 Azure 관리자가 전용 조회 계정과 위의 두 권한만 별도로 구성한 뒤 verify를 다시 실행합니다.

4. 같은 변경본으로 WEB/WAS 이미지를 빌드합니다. Azure DR Application Deployment에서 해당 커밋의 ECR 태그를 지정합니다. 앱은 /api/dr-ready가 200이어야 배포 확인에 성공합니다. /api/ready는 Azure에서 의도적으로 503입니다. 기존 이미지가 구동 중일 때는 DNS를 먼저 변경하지 마세요.

5. 관리자 관리 ci-access 단계의 IAM 정책 변경을 검토합니다. 새 권한은 soldeskdj.store A 레코드의 CREATE와 UPSERT입니다. AWS Infrastructure CI/CD의 dns-plan으로 이미 관리 중인 PRIMARY/SECONDARY 레코드와 상태 확인을 검토하고 dns-apply를 실행합니다. 기존 레코드의 Terraform 소유권이 누락된 경우 저장소의 DNS Import 절차를 먼저 검토합니다. 직접 CloudFront를 가리키는 aws-health 별칭은 평가를 끄고, 그 레코드를 가리키는 장애 조치용 루트 별칭은 평가를 켭니다.

6. DR Readiness Check 또는 bash dr/azure/check-dr-status.sh 로 DNS 정책, 양쪽 HTTPS, Azure Gateway IP, DB 조회와 복제를 확인합니다. 정상 시 AWS의 /api/ready 및 Azure의 /api/dr-ready가 200이어야 합니다. AWS가 실제로 끊긴 상황에서는 정상 복제를 요구하는 verify와 전체 점검은 실패할 수 있습니다.

## 전환과 복귀

Route 53은 30초 간격, 실패 기준 3회로 검사합니다. AWS가 비정상이고 Azure가 정상이면 Azure로 응답합니다. 실제 반영 시간은 분산 검사와 DNS 캐시에 따라 달라집니다. 양쪽이 모두 비정상이면 Route 53이 기본 레코드를 반환할 수 있습니다. AWS 복구 시 자동으로 기본 경로로 복귀합니다.

Azure 앱은 GET·HEAD·OPTIONS 외 요청을 403으로 차단하며 DB에서도 쓰기가 거부됩니다. AWS 연결이 끊겨도 수신한 로그를 모두 적용했고 SQL 스레드가 정상이라면 마지막 데이터로 조회합니다. 이때 경과 시간 제한은 없습니다. 아직 전송되지 않은 변경은 보이지 않을 수 있습니다. 복제 지연·중단은 별도로 모니터링하세요. AWS Cognito 로그인 및 S3 이미지도 AWS 장애의 영향을 받을 수 있습니다. Azure 쓰기 승격과 역복제는 수행하지 않습니다.

RDS IP가 바뀌면 sync-rds-plan 및 sync-rds로 /32를 갱신하세요. 배스천 IP가 바뀌면 새 SNAT 주소에 맞는 복제 계정을 먼저 검토하세요. 라우터 재생성 시 repair-network를 다시 실행합니다. 이전 Tailscale 장비나 데이터는 자동 삭제하지 않습니다. 롤백 시 AWS 정상 여부를 확인하고 DNS 변경을 먼저 검토하세요. Azure가 트래픽을 받는 동안 쓰기 가능한 구버전 앱을 배포하지 마세요.

## 검증 범위

이 변경본은 로컬 MySQL 8.4 두 대로 초기 적재, 후속 INSERT, 연결 중단 중 조회, 재접속과 쓰기 차단을 시험했습니다. 관리형 저장 프로시저는 로컬 MySQL 명령으로 대체했습니다. 실제 계정의 SSM·IAM, Azure 프로시저, Tailscale 승인, DNS 전환 및 복귀는 운영 환경에서 검증해야 합니다.

- [Azure Data-in replication 구성](https://learn.microsoft.com/en-us/azure/mysql/flexible-server/how-to-data-in-replication)
- [Azure Data-in replication 제약](https://learn.microsoft.com/en-us/azure/mysql/flexible-server/concepts-data-in-replication)
- [Route 53 장애 조치 별칭 규칙](https://docs.aws.amazon.com/Route53/latest/APIReference/API_ResourceRecordSet.html)
