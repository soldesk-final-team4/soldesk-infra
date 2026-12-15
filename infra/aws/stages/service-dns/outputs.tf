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

output "primary_health_check_id" {
  value = aws_route53_health_check.primary.id
}

output "secondary_health_check_id" {
  value = aws_route53_health_check.secondary.id
}

output "aws_health_fqdn" {
  value = aws_route53_record.aws_health.fqdn
}

output "azure_health_fqdn" {
  value = aws_route53_record.azure_health.fqdn
}