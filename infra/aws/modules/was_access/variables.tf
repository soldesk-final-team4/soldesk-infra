variable "name_prefix" {
  description = "리소스 명명규칙 접두사"
  type        = string
  default     = "SOL"
}

variable "eks_cluster_name" {
  description = "EKS 클러스터 이름"
  type        = string

  validation {
    condition     = length(var.eks_cluster_name) > 0
    error_message = "eks_cluster_name이 비어 있습니다."
  }
}

variable "namespace" {
  description = "WAS가 배포된 Kubernetes Namespace (k8s/manifests에 namespace 지정이 없으면 default)"
  type        = string
  default     = "default"
}

variable "service_account_name" {
  description = "WAS Pod의 ServiceAccount 이름 (k8s/manifests/was-serviceaccount.yaml과 동일)"
  type        = string
  default     = "soldesk-was"
}

variable "image_bucket_name" {
  description = "음식 사진 S3 버킷 이름"
  type        = string

  validation {
    condition     = length(var.image_bucket_name) > 0
    error_message = "image_bucket_name이 비어 있습니다."
  }
}

variable "db_secret_arns" {
  description = "WAS가 접근할 수 있는 Application DB Secret ARN 목록"
  type        = list(string)

  validation {
    condition     = length(var.db_secret_arns) > 0
    error_message = "db_secret_arns가 비어 있습니다."
  }
}

variable "tags" {
  description = "추가 태그"
  type        = map(string)
  default     = {}
}

variable "db_failover_state_parameter_arn" {
  description = "Runtime failover state parameter ARN"
  type        = string
}
