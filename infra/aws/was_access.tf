data "aws_s3_bucket" "food_images" {
  bucket = "sol-food-images-${var.aws_account_id}"
}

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

module "was_access" {
  count  = var.enable_was_access ? 1 : 0
  source = "./modules/was_access"

  name_prefix       = var.name_prefix
  eks_cluster_name  = module.eks.cluster_name
  image_bucket_name = data.aws_s3_bucket.food_images.id

  # Kubernetes 네이밍 연동
  namespace            = "sol-dining"
  service_account_name = "sol-was"

  db_failover_state_parameter_arn = aws_ssm_parameter.db_failover_state.arn

  db_secret_arns = concat(
    [aws_secretsmanager_secret.primary_app.arn],
    module.mysql_replica[*].app_secret_arn
  )
}

output "was_pod_role_arn" {
  value = one(module.was_access[*].role_arn)
}
