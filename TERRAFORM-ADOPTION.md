# 현재 운영 리소스를 Terraform으로 인수하기

기준은 soldesk-infra-main (5).zip과 SOL-EKS 실습에서 확인한 리소스다. 아래 명령은 Bash에서 저장소 최상위 경로를 기준으로 실행한다. 기존 Git 작업 폴더 전체를 교체하지 말고 새 브랜치에 추가된 세 디렉터리와 이 문서만 복사한다.

## 1. 대상과 실행 환경

| 디렉터리 | 기존 리소스 | 실행 환경 |
|---|---|---|
| infra/aws-lbc-release | kube-system의 Controller Helm 릴리스 | EKS API에 접속 가능하고 Helm 조회·관리 권한이 있는 환경 |
| infra/aws-service-dns | soldeskdj.store 루트 A 별칭 | ALB 및 Route 53을 조회하고 레코드를 관리할 수 있는 환경 |
| infra/aws-ci-access | GitHubActions-Terraform-Role의 기존 인라인 정책 2개 | 해당 정책을 관리하는 관리자 환경 |

세 디렉터리는 각각 독립 실행한다. 기존 AWS 워크플로의 자동 적용 경로 밖에 있으며 PR 병합만으로 실행되지 않는다. 실행 주체에는 각 backend.tf에 적힌 상태 객체의 읽기·쓰기, 해당 .tflock 객체의 읽기·쓰기·삭제, 필요한 버킷 목록 권한이 필요하다. 기존 persistent 상태 키 전용 정책은 새 키까지 포함하지 않는다. 버킷의 암호화·접근 정책도 기존 운영 설정을 따른다.

Terraform 1.10 이상, AWS CLI 및 jq를 준비한다. 사용 계정은 350353785437, 리전은 ap-northeast-2다. 저장소의 GitHub 변수 TF_STATE_BUCKET 값을 확인한다. 아래 예시는 실제로 사용한 버킷을 지정한다.

```bash
export TF_STATE_BUCKET=soldesk803-team4-tfstate
export AWS_REGION=ap-northeast-2
aws sts get-caller-identity --query Account --output text
```

이전처럼 AWS CLI 로그인만 성공하고 Terraform이 인증 정보를 읽지 못하면 해당 터미널에서 기존에 검증한 credential_process 프로필 또는 AWS CLI 임시 자격 증명 전달 방식을 사용한다.

## 2. Controller 릴리스 인수

```bash
helm list -n kube-system --filter '^aws-load-balancer-controller$'
helm get values aws-load-balancer-controller -n kube-system -o yaml
kubectl get deploy aws-load-balancer-controller -n kube-system
```

3.6.3, SOL-EKS, ap-northeast-2, 현재 VPC ID, serviceAccount.create=true와 이름을 main.tf와 대조한다. Terraform의 Helm provider는 EKS에서 읽은 endpoint와 CA, aws eks get-token을 사용한다. AWS CLI가 접근하는 역할에도 Kubernetes 권한이 필요하다.

```bash
D=infra/aws-lbc-release
terraform -chdir="$D" init -backend-config="bucket=$TF_STATE_BUCKET"
terraform -chdir="$D" validate
terraform -chdir="$D" plan -out=tfplan
```

기대 대상은 기존 릴리스 1개 import다. Helm은 repository를 릴리스 메타데이터에 보존하지 않고 provider와 CLI의 values 표현도 다를 수 있어 import와 함께 in-place update가 표시될 수 있다. 저장소·차트·버전·값의 차이를 확인한다. Helm update는 파드를 롤아웃할 수 있으므로 점검 시점에 승인한 계획만 적용한다. replace, destroy 또는 별도의 신규 릴리스 생성이 보이면 중단한다.

```bash
terraform -chdir="$D" apply tfplan
kubectl rollout status -n kube-system deployment/aws-load-balancer-controller
```

이후 같은 릴리스의 변경은 이 루트로 관리한다. Argo CD는 기존 Ingress를 계속 관리한다. 클러스터를 처음부터 재구축할 때는 새 환경에서 가져올 기존 릴리스가 없으므로 해당 import 블록을 제외하고 IAM 및 Pod Identity 준비 후 설치한다.

## 3. DNS 별칭 인수

현재 운영 레코드의 EvaluateTargetHealth를 조회한다. 이 값은 대화에서 확인되지 않았으므로 실제 결과를 입력으로 보관한다.

```bash
D=infra/aws-service-dns
(
  set -euo pipefail
  aws route53 list-resource-record-sets --hosted-zone-id Z021108911LKYR6GOH71L \
    --query "ResourceRecordSets[?Name=='soldeskdj.store.' && Type=='A'].AliasTarget" \
    --output json |
    jq -e 'if length == 1 and (.[0].EvaluateTargetHealth | type) == "boolean"
           then {evaluate_target_health: .[0].EvaluateTargetHealth}
           else error("단일 A 별칭을 확인하세요") end' > "$D/live-settings.json.tmp"
  mv "$D/live-settings.json.tmp" "$D/live-settings.json"
)
```

```bash
terraform -chdir="$D" init -backend-config="bucket=$TF_STATE_BUCKET"
terraform -chdir="$D" validate
terraform -chdir="$D" plan -var-file=live-settings.json -out=tfplan
```

DNS는 1 to import, 0 to add, 0 to change, 0 to destroy인지 확인한 뒤 apply한다. alias 대상은 SOL-Web-ALB의 DNS 이름과 canonical hosted zone ID이다. 서비스의 퍼블릭 hosted zone ID와 ALB hosted zone ID는 용도가 다르다. 기존 NS, SOA, login 레코드는 범위 밖이다.

```bash
terraform -chdir="$D" apply tfplan
curl -fsS https://soldeskdj.store/api/ready
```

## 4. 배포 역할의 실제 정책 인수

먼저 실제 인라인 정책 이름을 확인한다. 아래 예시는 대화에서 제안한 이름이므로 AWS의 실제 이름에 맞춰 바꾼다. 관리형 정책을 연결한 경우 이 단계의 인라인 정책 타입과 다르므로 적용을 중단한다. 아래 스냅샷은 최초 편입 시에만 생성한다. 이후에는 검토한 JSON을 Git에서 관리한다.

```bash
aws iam list-role-policies --role-name GitHubActions-Terraform-Role
```

```bash
D=infra/aws-ci-access
(
  set -euo pipefail
  role=GitHubActions-Terraform-Role
  fetch_policy() {
    aws iam get-role-policy --role-name "$role" --policy-name "$1" --output json |
      jq -ce 'select((.PolicyDocument | type) == "object") | {name:.PolicyName, document:(.PolicyDocument|tojson)}'
  }
  controller=$(fetch_policy AllowTerraformDeploySolLoadBalancerController)
  state=$(fetch_policy TerraformPersistentStateAccess)
  jq -n --argjson c "$controller" --argjson s "$state" \
    '{controller_policy:$c, persistent_state_policy:$s}' > "$D/live-settings.json.tmp"
  mv "$D/live-settings.json.tmp" "$D/live-settings.json"
)
```

```bash
terraform -chdir="$D" init -backend-config="bucket=$TF_STATE_BUCKET"
terraform -chdir="$D" validate
terraform -chdir="$D" plan -var-file=live-settings.json -out=tfplan
```

2 to import, 0 to add, 0 to change, 0 to destroy를 확인하고 관리자 환경에서 terraform -chdir="$D" apply tfplan을 실행한다. 코드 인수 과정에서 배포 역할에 새로운 IAM 권한을 추가하지 않는다.

## 5. Git과 검증

DNS와 IAM의 live-settings.json은 값을 확인한 후 각 디렉터리에 함께 커밋한다. 이후 plan에도 -var-file=live-settings.json을 사용한다. provider lock 파일도 팀의 플랫폼과 맞춰 검토한다. 상태 파일, tfplan, 인증 토큰은 커밋하지 않는다. 적용 후 같은 입력으로 다시 plan을 실행해 차이가 없는지 확인한다. 새 루트용 CI 실행을 추가할 경우 GitHub 호스팅 러너에서 EKS private API 접근이 가능한지 별도로 확인한다.

기존 RDS, Cognito, Ingress, WAS IAM, Controller IAM은 원래 파일과 상태 경계를 유지한다. ACM 인증서는 기존 Ingress가 발급 완료된 ARN을 참조한다. CloudShell 접근 CIDR은 기존 EKS 워크플로가 EKS_API_ACCESS_CIDRS를 입력으로 받는다. HPA, Metrics Server, 명시적인 AZ 분산 제약은 별도의 신규 구현 대상이다.
