###############################################################################
# SOL Dining - SES Variables
###############################################################################

variable "domain_name" {
  description = "Verified SES sending domain"
  type        = string
}

variable "route53_zone_id" {
  description = "Existing public Route53 hosted zone ID"
  type        = string
}
