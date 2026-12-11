#------------------------------------------------------------------------------
# Outputs
#------------------------------------------------------------------------------

output "web_domain" {
  description = "WEB 서비스 도메인"
  value       = aws_route53_record.web.fqdn
}

output "web_service_url" {
  description = "WEB 서비스 접속 URL"
  value       = "https://${aws_route53_record.web.fqdn}"
}
