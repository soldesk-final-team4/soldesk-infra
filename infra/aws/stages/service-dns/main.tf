#------------------------------------------------------------------------------
# Variables
#------------------------------------------------------------------------------

# CloudFront Stage에서 생성된 DNS 주소 전달
variable "cloudfront_domain_name" {
  description = "현재 CloudFront Distribution DNS 주소"
  type        = string
}

# CloudFront Alias 연결용 Hosted Zone ID 전달
variable "cloudfront_hosted_zone_id" {
  description = "CloudFront Hosted Zone ID"
  type        = string
}

variable "evaluate_target_health" {
  description = "Route 53 Alias Target Health Evaluation"
  type        = bool
  nullable    = false
  default     = false
}

#------------------------------------------------------------------------------
# Route 53 - WEB 서비스 도메인
#------------------------------------------------------------------------------

resource "aws_route53_record" "web" {
  zone_id = "Z021108911LKYR6GOH71L"
  name    = "soldeskdj.store"
  type    = "A"

  alias {
    name                   = var.cloudfront_domain_name
    zone_id                = var.cloudfront_hosted_zone_id
    evaluate_target_health = var.evaluate_target_health
  }
}
