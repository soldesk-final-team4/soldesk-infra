#------------------------------------------------------------------------------
# Bastion RDS Secret ARN
#------------------------------------------------------------------------------

variable "bastion_rds_secret_arn" {
  description = "Bastion에서 DDL 실행 시 사용할 RDS Master Secret ARN"
  type        = string
}


#------------------------------------------------------------------------------
# Cognito User Pool ARN
#------------------------------------------------------------------------------

variable "cognito_user_pool_arn" {
  description = "Cognito User Pool ARN for Lambda IAM Policy"
  type        = string
}

variable "bastion_rds_app_secret_arn" {
  description = "RDS WAS application Secret ARN"
  type        = string
}
