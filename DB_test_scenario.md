# 먼저 AWS 인증 상태와 기존 Terraform State Bucket 환경변수를 확인
export AWS_REGION=ap-northeast-2
export AWS_DEFAULT_REGION=ap-northeast-2

aws sts get-caller-identity

echo "===== Terraform State Bucket ====="
echo "${TF_STATE_BUCKET:-NOT_CONFIGURED}"


# AWS 인증이 만료됐다면 다음 명령어로 갱신
aws login --remote --profile default

export AWS_PROFILE=default

aws sts get-caller-identity


export TF_STATE_BUCKET="soldesk803-team4-tfstate"