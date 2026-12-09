#------------------------------------------------------------------------------
# Outputs
#------------------------------------------------------------------------------

output "web_domain" {
  description = "WEB 서비스 도메인"
  value       = aws_route53_record.web.fqdn
}

output "web_alb_dns_name" {
  description = "현재 ALB DNS 주소"
  value       = data.aws_lb.web.dns_name
}

output "web_alb_zone_id" {
  description = "ALB Hosted Zone ID"
  value       = data.aws_lb.web.zone_id
}

output "web_service_url" {
  description = "WEB 서비스 접속 URL"
  value       = "https://${aws_route53_record.web.fqdn}"
}
