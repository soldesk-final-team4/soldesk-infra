###############################################################################
# SOL Dining - Reservation Notification Variables
###############################################################################

variable "aws_region" {
  description = "AWS deployment region"
  type        = string
}

variable "cognito_user_pool_id" {
  description = "Existing Cognito User Pool ID"
  type        = string
}

variable "homepage_url" {
  description = "SOL Dining homepage URL"
  type        = string
}

variable "ses_from_email" {
  description = "SES reservation notification sender"
  type        = string
}

variable "ses_reply_to" {
  description = "Customer reply email address"
  type        = string
}

variable "ses_return_path" {
  description = "SES bounce and complaint feedback address"
  type        = string
}
