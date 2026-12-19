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
  default     = true
  validation {
    condition     = var.evaluate_target_health
    error_message = "The apex failover alias must evaluate the aws-health record."
  }
}

#------------------------------------------------------------------------------
# Route 53 - WEB 서비스 도메인
#------------------------------------------------------------------------------

# 기존 Terraform address를 유지하여 output 및 호출부와의 호환성 보존.
# 기존 Failover 레코드가 AWS에만 존재한다면 먼저 adopt-service-dns.sh 실행.
resource "aws_route53_record" "web" {
  zone_id         = "Z021108911LKYR6GOH71L"
  name            = "soldeskdj.store"
  type            = "A"
  set_identifier  = "AWS-PRIMARY"
  health_check_id = aws_route53_health_check.primary.id

  failover_routing_policy {
    type = "PRIMARY"
  }

  alias {
    name                   = aws_route53_record.aws_health.fqdn
    zone_id                = aws_route53_record.aws_health.zone_id
    evaluate_target_health = var.evaluate_target_health
  }
}

# Azure Gateway IP는 azure-health 레코드와 동일한 변수를 사용한다.
resource "aws_route53_record" "web_secondary" {
  zone_id         = "Z021108911LKYR6GOH71L"
  name            = "soldeskdj.store"
  type            = "A"
  set_identifier  = "AZURE-SECONDARY"
  health_check_id = aws_route53_health_check.secondary.id
  ttl             = 60
  records         = [var.azure_gateway_public_ip]

  failover_routing_policy {
    type = "SECONDARY"
  }
}
