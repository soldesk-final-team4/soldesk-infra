###############################################################################
# CloudFront Module - Outputs
# - CloudFront Distribution 정보 반환
# - Route 53 DNS 연동
# - WAF 및 OAC 정보 반환
# - 모니터링 및 외부 Stage 연동
###############################################################################

#------------------------------------------------------------------------------
# 1. CloudFront Outputs
#------------------------------------------------------------------------------

output "distribution_id" {
  description = "CloudFront Distribution ID"
  value       = aws_cloudfront_distribution.web.id
}

output "distribution_arn" {
  description = "CloudFront Distribution ARN"
  value       = aws_cloudfront_distribution.web.arn
}

output "distribution_domain_name" {
  description = "CloudFront Distribution DNS 주소"
  value       = aws_cloudfront_distribution.web.domain_name
}

output "distribution_hosted_zone_id" {
  description = "Route 53 연결용 CloudFront Hosted Zone ID"
  value       = aws_cloudfront_distribution.web.hosted_zone_id
}


#------------------------------------------------------------------------------
# 2. AWS WAF Outputs
#------------------------------------------------------------------------------

output "waf_id" {
  description = "AWS WAF Web ACL ID"
  value       = aws_wafv2_web_acl.web.id
}

output "waf_arn" {
  description = "AWS WAF Web ACL ARN"
  value       = aws_wafv2_web_acl.web.arn
}

output "waf_name" {
  description = "AWS WAF Web ACL 이름"
  value       = aws_wafv2_web_acl.web.name
}


#------------------------------------------------------------------------------
# 3. S3 OAC Outputs
#------------------------------------------------------------------------------

output "oac_id" {
  description = "S3 Origin Access Control ID"
  value       = aws_cloudfront_origin_access_control.food_images.id
}


#------------------------------------------------------------------------------
# 4. CloudFront Pricing Plan Outputs
#------------------------------------------------------------------------------

output "pricing_plan_arn" {
  description = "CloudFront Free Plan Subscription ARN"
  value       = aws_pricingplanmanager_subscription.cloudfront.arn
}

#------------------------------------------------------------------------------
# CloudFront Origin Verification
#------------------------------------------------------------------------------

output "origin_verify_header_value" {
  description = "CloudFront Origin 검증용 비밀 헤더 값"
  value       = random_id.origin_verify.hex
  sensitive   = true
}
