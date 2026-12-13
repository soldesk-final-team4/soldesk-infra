###############################################################################
# SOL Dining - SES Outputs
###############################################################################

output "ses_domain" {
  description = "SES sending domain"
  value       = aws_sesv2_email_identity.domain.email_identity
}

output "ses_identity_arn" {
  description = "SES domain identity ARN"
  value       = aws_sesv2_email_identity.domain.arn
}

output "dkim_record_names" {
  description = "Route53 DKIM record names"
  value       = aws_route53_record.dkim[*].fqdn
}
