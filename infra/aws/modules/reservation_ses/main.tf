###############################################################################
# SOL Dining - Amazon SES Domain & DKIM
###############################################################################

# SES 발신 도메인
resource "aws_sesv2_email_identity" "domain" {
  email_identity = var.domain_name

  dkim_signing_attributes {
    next_signing_key_length = "RSA_2048_BIT"
  }

  lifecycle {
    prevent_destroy = true
  }
}

# DKIM 토큰 정렬
locals {
  dkim_tokens = sort(tolist(
    aws_sesv2_email_identity.domain.dkim_signing_attributes[0].tokens
  ))
}

# Route53 DKIM 인증용 CNAME 레코드
resource "aws_route53_record" "dkim" {
  count = 3

  zone_id = var.route53_zone_id

  name = "${local.dkim_tokens[count.index]}._domainkey.${var.domain_name}"

  type = "CNAME"
  ttl  = 1800

  records = [
    "${local.dkim_tokens[count.index]}.dkim.amazonses.com"
  ]

  lifecycle {
    prevent_destroy = true
  }
}
