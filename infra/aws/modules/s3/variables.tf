#------------------------------------------------------------------------------
# S3 Bucket 기본 설정
#------------------------------------------------------------------------------

variable "bucket_name" {
  description = "음식 이미지 저장용 S3 Bucket 이름"
  type        = string
}

variable "force_destroy" {
  description = "Bucket 삭제 시 내부 Object도 함께 삭제할지 여부"
  type        = bool
  default     = false
}

variable "enable_versioning" {
  description = "S3 Bucket Versioning 활성화 여부"
  type        = bool
  default     = true
}

variable "tags" {
  description = "S3 Bucket 추가 태그"
  type        = map(string)
  default     = {}
}
