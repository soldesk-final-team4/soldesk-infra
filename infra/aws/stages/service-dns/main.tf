#------------------------------------------------------------------------------
# AWS Load Balancer 조회
#------------------------------------------------------------------------------
# AWS Load Balancer Controller가 생성한 ALB를 이름으로 조회한다.

data "aws_lb" "web" {
  name = "SOL-Web-ALB"
}

#------------------------------------------------------------------------------
# Variables
#------------------------------------------------------------------------------

variable "evaluate_target_health" {
  description = "Route 53 Alias Target Health Evaluation"
  type        = bool
  nullable    = false
  default     = true
}

#------------------------------------------------------------------------------
# Route 53 - WEB 서비스 도메인
#------------------------------------------------------------------------------

resource "aws_route53_record" "web" {
  zone_id = "Z021108911LKYR6GOH71L"
  name    = "soldeskdj.store"
  type    = "A"

  alias {
    name                   = "dualstack.${trimprefix(data.aws_lb.web.dns_name, "dualstack.")}"
    zone_id                = data.aws_lb.web.zone_id
    evaluate_target_health = var.evaluate_target_health
  }

  lifecycle {
    prevent_destroy = true
  }
}
