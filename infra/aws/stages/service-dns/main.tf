# ALB는 Argo CD가 배포한 Ingress를 통해 Controller가 관리한다.
data "aws_lb" "web" {
  name = "SOL-Web-ALB"
}

variable "evaluate_target_health" {
  description = "현재 Route 53 별칭의 EvaluateTargetHealth 값"
  type        = bool
  nullable    = false
  default     = true
}

# 서비스 루트 도메인의 기존 A 별칭을 관리한다.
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

#import {
#  to = aws_route53_record.web
#  id = "Z021108911LKYR6GOH71L_soldeskdj.store_A"
#}
