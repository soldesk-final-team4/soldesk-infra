# =====================================
# WAS Pod IAM 권한 (EKS Pod Identity)
# - 기본은 비활성(false). EKS 클러스터, S3 버킷, DB Secret이 준비된 뒤에 켠다.
# - aws-infra.yml의 TF_VAR_* 로 값을 넣는다.
# =====================================

variable "enable_was_access" {
  description = "WAS Pod IAM 역할과 Pod Identity 연결 생성 여부"
  type        = bool
  default     = false
}

variable "eks_cluster_name" {
  description = "EKS 클러스터 이름"
  type        = string
  default     = ""
}

variable "image_bucket_name" {
  description = "음식 사진 S3 버킷 이름"
  type        = string
  default     = ""
}

variable "db_secret_arn" {
  description = "앱용 DB 접속 Secret ARN (RDS 자동 생성 마스터 Secret이 아님)"
  type        = string
  default     = ""
}

module "was_access" {
  count  = var.enable_was_access ? 1 : 0
  source = "./modules/was_access"

  name_prefix      = var.name_prefix
  eks_cluster_name = var.eks_cluster_name
  #image_bucket_name = var.image_bucket_name
  image_bucket_name = module.s3.bucket_name
  db_secret_arn     = var.db_secret_arn
}

output "was_pod_role_arn" {
  value = one(module.was_access[*].role_arn)
}
