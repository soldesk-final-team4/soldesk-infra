
variable "azure_gateway_public_ip" {
  type = string
}

resource "aws_route53_record" "aws_health" {
  zone_id = "Z021108911LKYR6GOH71L"
  name    = "aws-health.soldeskdj.store"
  type    = "A"

  alias {
    name                   = var.cloudfront_domain_name
    zone_id                = var.cloudfront_hosted_zone_id
    evaluate_target_health = false
  }
}

resource "aws_route53_record" "azure_health" {
  zone_id = "Z021108911LKYR6GOH71L"
  name    = "azure-health.soldeskdj.store"
  type    = "A"
  ttl     = 60

  records = [var.azure_gateway_public_ip]
}

locals {
  health_regions = [
    "ap-northeast-1",
    "ap-southeast-1",
    "ap-southeast-2",
    "eu-west-1",
    "sa-east-1",
    "us-east-1",
    "us-west-1",
    "us-west-2"
  ]
}

resource "aws_route53_health_check" "primary" {
  fqdn               = aws_route53_record.aws_health.fqdn
  port               = 443
  type               = "HTTPS"
  resource_path      = "/api/ready"
  request_interval   = 30
  failure_threshold  = 3
  enable_sni         = true
  invert_healthcheck = false
  disabled           = false
  regions            = local.health_regions

  tags = {
    Name        = "SQL-AWS-Primary-HealthCheck"
    Cloud       = "AWS"
    Environment = "dev"
    Project     = "soldesk"
    Purpose     = "DNS-Failover"
    Team        = "Team4"
  }
}

resource "aws_route53_health_check" "secondary" {
  fqdn               = aws_route53_record.azure_health.fqdn
  port               = 443
  type               = "HTTPS"
  resource_path      = "/api/dr-ready"
  request_interval   = 30
  failure_threshold  = 3
  enable_sni         = true
  invert_healthcheck = false
  disabled           = false
  regions            = local.health_regions

  tags = {
    Name = "SOL-Azure-Secondary-HealthCheck"
  }
}
