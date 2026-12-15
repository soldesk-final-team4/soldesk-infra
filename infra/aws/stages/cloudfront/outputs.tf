###############################################################################
# CloudFront Stage - Outputs
# - Route 53 연동
# - 보안 자동화 및 모니터링 연동
###############################################################################

#------------------------------------------------------------------------------
# 1. CloudFront 정보
#------------------------------------------------------------------------------

output "distribution_id" {
  description = "CloudFront Distribution ID"
  value       = try(module.cloudfront[0].distribution_id, null)
}

output "distribution_arn" {
  description = "CloudFront Distribution ARN"
  value       = try(module.cloudfront[0].distribution_arn, null)
}

output "distribution_domain_name" {
  description = "CloudFront DNS 주소"
  value       = try(module.cloudfront[0].distribution_domain_name, null)
}

output "distribution_hosted_zone_id" {
  description = "Route 53 Alias 연결용 Zone ID"
  value       = try(module.cloudfront[0].distribution_hosted_zone_id, null)
}


#------------------------------------------------------------------------------
# 2. 보안 리소스 정보
#------------------------------------------------------------------------------

output "waf_name" {
  description = "WAF Web ACL 이름"
  value       = try(module.cloudfront[0].waf_name, null)
}

output "waf_arn" {
  description = "WAF Web ACL ARN"
  value       = try(module.cloudfront[0].waf_arn, null)
}

output "oac_id" {
  description = "S3 OAC ID"
  value       = try(module.cloudfront[0].oac_id, null)
}

output "pricing_plan_arn" {
  description = "CloudFront Free Plan Subscription ARN"
  value       = try(module.cloudfront[0].pricing_plan_arn, null)
}

#------------------------------------------------------------------------------
# 3. CloudFront Origin Verification
#------------------------------------------------------------------------------

output "origin_verify_header_value" {
  description = "CloudFront Origin 검증용 비밀 헤더 값"
  value       = try(module.cloudfront[0].origin_verify_header_value, null)
  sensitive   = true
}
