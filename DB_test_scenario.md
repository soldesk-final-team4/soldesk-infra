> 현재 EC2_PRIMARY라면 [Failback 테스트 절차](DB_FAILBACK_KO.md)에서 `status`부터 확인하세요. 아래는 AWS CLI 환경 설정 참고 자료입니다.

# AWS 인증이 만료됐다면 다음 명령어로 갱신
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
unset AWS_PROFILE AWS_DEFAULT_PROFILE

export AWS_REGION=ap-northeast-2
export AWS_DEFAULT_REGION=ap-northeast-2
export AWS_EC2_METADATA_DISABLED=true

aws login --remote --profile default

# Terraform 인증 연동 및 Backend 초기화
export AWS_PROFILE=default
export AWS_REGION=ap-northeast-2
export AWS_DEFAULT_REGION=ap-northeast-2
export AWS_SDK_LOAD_CONFIG=1
export AWS_EC2_METADATA_DISABLED=true
export TF_STATE_BUCKET="soldesk803-team4-tfstate"
export BASE_URL="https://soldeskdj.store"

unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN

aws sts get-caller-identity &&

AWS_TEMP_CREDS=$(aws configure export-credentials \
  --profile default --format env) &&

eval "$AWS_TEMP_CREDS" &&
unset AWS_TEMP_CREDS &&

echo "===== AWS Authentication SUCCESS =====" &&

terraform -chdir=infra/aws init \
  -reconfigure \
  -input=false \
  -backend-config="bucket=${TF_STATE_BUCKET}" &&

echo "===== Terraform Init SUCCESS =====" &&

RDS_ID=$(terraform -chdir=infra/aws output -raw rds_instance_id) &&

REPLICA_ID=$(terraform -chdir=infra/aws output -raw mysql_replica_instance_id) &&

RDS_HOST=$(terraform -chdir=infra/aws output -raw rds_address) &&

QUARANTINE_SG=$(terraform -chdir=infra/aws output -raw rds_quarantine_security_group_id) &&

RECOVERY_SG=$(terraform -chdir=infra/aws output -raw rds_recovery_security_group_id) &&

NORMAL_SG=$(terraform -chdir=infra/aws output -json security_group_ids | jq -er '.rds | select(type == "string" and length > 0)') &&

AUTO_FAILOVER_TABLE=$(terraform -chdir=infra/aws output -raw db_auto_failover_table) &&

export RDS_ID REPLICA_ID RDS_HOST \
  QUARANTINE_SG RECOVERY_SG NORMAL_SG AUTO_FAILOVER_TABLE &&

echo "===== HA Test Environment SUCCESS =====" &&

printf '%s\n' \
  "RDS_ID              : $RDS_ID" \
  "REPLICA_ID          : $REPLICA_ID" \
  "RDS_HOST            : $RDS_HOST" \
  "QUARANTINE_SG       : $QUARANTINE_SG" \
  "RECOVERY_SG         : $RECOVERY_SG" \
  "NORMAL_SG           : $NORMAL_SG" \
  "AUTO_FAILOVER_TABLE : $AUTO_FAILOVER_TABLE"

export AWS_REGION=ap-northeast-2
export AWS_DEFAULT_REGION=ap-northeast-2
export BASE_URL=https://soldeskdj.store

RDS_ID=$(terraform -chdir=infra/aws output -raw rds_instance_id) &&
REPLICA_ID=$(terraform -chdir=infra/aws output -raw mysql_replica_instance_id) &&
RDS_HOST=$(terraform -chdir=infra/aws output -raw rds_address) &&
QUARANTINE_SG=$(terraform -chdir=infra/aws output -raw rds_quarantine_security_group_id) &&
RECOVERY_SG=$(terraform -chdir=infra/aws output -raw rds_recovery_security_group_id) &&
NORMAL_SG=$(terraform -chdir=infra/aws output -json security_group_ids | jq -er .rds) &&

export RDS_ID REPLICA_ID RDS_HOST \
  QUARANTINE_SG RECOVERY_SG NORMAL_SG &&

echo "===== HA Test Environment SUCCESS (Except DynamoDB) =====" &&

printf '%s\n' \
  "RDS_ID        : $RDS_ID" \
  "REPLICA_ID    : $REPLICA_ID" \
  "RDS_HOST      : $RDS_HOST" \
  "QUARANTINE_SG : $QUARANTINE_SG" \
  "RECOVERY_SG   : $RECOVERY_SG" \
  "NORMAL_SG     : $NORMAL_SG"