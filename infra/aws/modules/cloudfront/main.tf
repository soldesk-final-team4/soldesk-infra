###############################################################################
# CloudFront Module
# - CloudFront CDN 기반 웹 서비스 및 이미지 캐싱
# - ALB / S3 이중 Origin 구성
# - S3 OAC 기반 비공개 이미지 접근
# - AWS WAF 관리형 규칙 및 Rate Limiting
# - ALB Origin Header 검증
# - CloudFront Free Plan 적용
# - Destroy / Apply 기반 반복 재구축 지원
###############################################################################

#------------------------------------------------------------------------------
# 1. AWS Managed Cache Policy 조회
#------------------------------------------------------------------------------

# 동적 웹 서비스 및 API 캐싱 비활성화
data "aws_cloudfront_cache_policy" "disabled" {
  name = "Managed-CachingDisabled"
}

# 승인된 음식 이미지 캐싱 최적화
data "aws_cloudfront_cache_policy" "optimized" {
  name = "Managed-CachingOptimized"
}

# 사용자 요청의 Header / Cookie / Query String 전달
data "aws_cloudfront_origin_request_policy" "all_viewer" {
  name = "Managed-AllViewer"
}

# 정적 콘텐츠 요청의 Host Header 전달
data "aws_cloudfront_origin_request_policy" "host_header_only" {
  name = "Managed-HostHeaderOnly"
}


#------------------------------------------------------------------------------
# 2. S3 Origin Access Control (OAC)
#------------------------------------------------------------------------------

resource "aws_cloudfront_origin_access_control" "food_images" {
  name                              = "${var.name_prefix}-images-oac"
  description                       = "CloudFront access to approved food images"
  origin_access_control_origin_type = "s3"

  # CloudFront의 S3 요청에 항상 서명
  signing_behavior = "always"
  signing_protocol = "sigv4"
}


#------------------------------------------------------------------------------
# 3. ALB Origin 검증용 비밀값 생성
#------------------------------------------------------------------------------

resource "random_id" "origin_verify" {

  # 32 Byte 무작위 값 생성 (64자리 Hex 문자열)
  byte_length = 32
}


#------------------------------------------------------------------------------
# 4. AWS WAF Web ACL
#------------------------------------------------------------------------------

resource "aws_wafv2_web_acl" "web" {
  provider = aws.virginia

  name        = "${var.name_prefix}-waf"
  description = "SOL Dining CloudFront Web Protection"
  scope       = "CLOUDFRONT"

  # 보안 규칙에 해당하지 않는 정상 요청 허용
  default_action {
    allow {}
  }

  #--------------------------------------------------------------------------
  # 4-1. Amazon IP Reputation List
  #--------------------------------------------------------------------------
  # AWS에서 식별한 악성 IP 기반 요청 방어

  rule {
    name     = "AWS-AWSManagedRulesAmazonIpReputationList"
    priority = 0

    override_action {
      none {}
    }

    statement {
      managed_rule_group_statement {
        name        = "AWSManagedRulesAmazonIpReputationList"
        vendor_name = "AWS"
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "AmazonIpReputationList"
      sampled_requests_enabled   = true
    }
  }

  #--------------------------------------------------------------------------
  # 4-2. Common Rule Set
  #--------------------------------------------------------------------------
  # XSS 및 일반적인 웹 애플리케이션 공격 방어

  rule {
    name     = "AWS-AWSManagedRulesCommonRuleSet"
    priority = 1

    override_action {
      none {}
    }

    statement {
      managed_rule_group_statement {
        name        = "AWSManagedRulesCommonRuleSet"
        vendor_name = "AWS"

        rule_action_override {
          name = "SizeRestrictions_BODY"

          action_to_use {
            count {}
          }
        }
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "CommonRuleSet"
      sampled_requests_enabled   = true
    }
  }

  #--------------------------------------------------------------------------
  # 4-3. Known Bad Inputs Rule Set
  #--------------------------------------------------------------------------
  # 알려진 취약 경로 및 취약점 악용 요청 방어

  rule {
    name     = "AWS-AWSManagedRulesKnownBadInputsRuleSet"
    priority = 2

    override_action {
      none {}
    }

    statement {
      managed_rule_group_statement {
        name        = "AWSManagedRulesKnownBadInputsRuleSet"
        vendor_name = "AWS"
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "KnownBadInputsRuleSet"
      sampled_requests_enabled   = true
    }
  }

  #--------------------------------------------------------------------------
  # 4-4. Rate Limiting
  #--------------------------------------------------------------------------
  # 동일 Source IP의 과도한 요청 제한
  # 운영 기준: 최근 5분 동안 IP당 500회

  rule {
    name     = "SOL-RateLimit-IP"
    priority = 3

    action {
      block {}
    }

    statement {
      rate_based_statement {
        limit                 = var.rate_limit
        aggregate_key_type    = "IP"
        evaluation_window_sec = 300
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "SOL-RateLimit-IP"
      sampled_requests_enabled   = true
    }
  }

  #--------------------------------------------------------------------------
  # 4-5. 이미지 업로드 본문 크기 예외 처리
  #--------------------------------------------------------------------------

  # rule {
  #   name     = "SOL-BodySizeProtection"
  #   priority = 4

  #   action {
  #     block {}
  #   }

  #   statement {
  #     and_statement {
  #       statement {
  #         label_match_statement {
  #           scope = "LABEL"
  #           key   = "awswaf:managed:aws:core-rule-set:SizeRestrictions_Body"
  #         }
  #       }

  #       statement {
  #         not_statement {
  #           statement {
  #             and_statement {
  #               statement {
  #                 byte_match_statement {
  #                   search_string         = "/api/owner/restaurants"
  #                   positional_constraint = "EXACTLY"

  #                   field_to_match {
  #                     uri_path {}
  #                   }

  #                   text_transformation {
  #                     priority = 0
  #                     type     = "NONE"
  #                   }
  #                 }
  #               }

  #               statement {
  #                 byte_match_statement {
  #                   search_string         = "POST"
  #                   positional_constraint = "EXACTLY"

  #                   field_to_match {
  #                     method {}
  #                   }

  #                   text_transformation {
  #                     priority = 0
  #                     type     = "NONE"
  #                   }
  #                 }
  #               }
  #             }
  #           }
  #         }
  #       }
  #     }
  #   }

  #   visibility_config {
  #     cloudwatch_metrics_enabled = true
  #     metric_name                = "SOL-BodySizeProtection"
  #     sampled_requests_enabled   = true
  #   }
  # }


  #--------------------------------------------------------------------------
  # 4-6. WAF 모니터링
  #--------------------------------------------------------------------------

  visibility_config {
    cloudwatch_metrics_enabled = true
    metric_name                = "${var.name_prefix}-waf"
    sampled_requests_enabled   = true
  }

  tags = merge(var.tags, {
    Name = "${var.name_prefix}-waf"
  })
}


#------------------------------------------------------------------------------
# 5. CloudFront Distribution
#------------------------------------------------------------------------------

resource "aws_cloudfront_distribution" "web" {

  # 기본 설정
  enabled         = true
  is_ipv6_enabled = true
  comment         = "${var.name_prefix}-cloudfront"
  aliases = distinct(concat(
    [var.domain_name],
    var.additional_aliases
  ))

  # 모든 CloudFront Edge Location 사용
  price_class = "PriceClass_All"

  # 배포 완료까지 대기
  wait_for_deployment = true

  # Destroy 시 실제 Distribution 삭제
  retain_on_delete = false

  # AWS WAF 연결
  web_acl_id = aws_wafv2_web_acl.web.arn

  #--------------------------------------------------------------------------
  # 5-1. ALB Origin
  #--------------------------------------------------------------------------
  # 현재 생성된 ALB DNS 주소를 외부에서 전달받아 연결

  origin {
    domain_name = var.alb_dns_name
    origin_id   = "sol-web-alb-origin"

    # CloudFront를 통한 요청인지 ALB에서 검증
    custom_header {
      name  = "X-SOL-Origin-Verify"
      value = sensitive(random_id.origin_verify.hex)
    }

    custom_origin_config {
      http_port              = 80
      https_port             = 443
      origin_protocol_policy = "https-only"
      origin_ssl_protocols   = ["TLSv1.2"]
    }
  }

  #--------------------------------------------------------------------------
  # 5-2. S3 Origin
  #--------------------------------------------------------------------------
  # OAC를 통해 비공개 S3 Bucket 접근

  origin {
    domain_name = var.bucket_regional_domain_name
    origin_id   = "sol-food-images-origin"

    origin_access_control_id = aws_cloudfront_origin_access_control.food_images.id
  }

  #--------------------------------------------------------------------------
  # 5-3. Default Cache Behavior
  #--------------------------------------------------------------------------
  # 일반 웹 서비스 및 API 요청은 ALB로 전달
  # 로그인 및 동적 데이터의 캐싱 방지

  default_cache_behavior {
    target_origin_id = "sol-web-alb-origin"

    # HTTP 요청을 HTTPS로 전환
    viewer_protocol_policy = "redirect-to-https"

    # 웹 서비스 및 API 요청 메서드 허용
    allowed_methods = [
      "GET",
      "HEAD",
      "OPTIONS",
      "PUT",
      "POST",
      "PATCH",
      "DELETE"
    ]

    cached_methods = [
      "GET",
      "HEAD"
    ]

    # 동적 요청 캐싱 비활성화
    cache_policy_id = data.aws_cloudfront_cache_policy.disabled.id

    # 인증정보 및 사용자 요청 전달
    origin_request_policy_id = data.aws_cloudfront_origin_request_policy.all_viewer.id
  }

  #--------------------------------------------------------------------------
  # 5-4. Approved Image Cache Behavior
  #--------------------------------------------------------------------------
  # 관리자 승인 완료된 음식 이미지 요청을 S3로 전달

  ordered_cache_behavior {
    path_pattern     = "/approved/*"
    target_origin_id = "sol-food-images-origin"

    viewer_protocol_policy = "redirect-to-https"

    # 이미지 조회 요청만 허용
    allowed_methods = [
      "GET",
      "HEAD"
    ]

    cached_methods = [
      "GET",
      "HEAD"
    ]

    # AWS Managed CachingOptimized 적용
    cache_policy_id = data.aws_cloudfront_cache_policy.optimized.id

    # 지원 가능한 콘텐츠 자동 압축
    compress = true
  }

  #--------------------------------------------------------------------------
  # 5-4-1. Static Web Assets Cache Behavior
  #--------------------------------------------------------------------------
  # CSS / JavaScript / Logo / SVG 글로벌 CDN 캐싱

  dynamic "ordered_cache_behavior" {
    for_each = [
      "/assets/*",
      "/styles.css",
      "/app.js"
    ]

    content {
      path_pattern     = ordered_cache_behavior.value
      target_origin_id = "sol-web-alb-origin"

      viewer_protocol_policy = "redirect-to-https"

      allowed_methods = [
        "GET",
        "HEAD"
      ]

      cached_methods = [
        "GET",
        "HEAD"
      ]

      cache_policy_id = data.aws_cloudfront_cache_policy.optimized.id

      origin_request_policy_id = data.aws_cloudfront_origin_request_policy.host_header_only.id

      compress = true
    }
  }

  #--------------------------------------------------------------------------
  # 5-5. Geographic Restrictions
  #--------------------------------------------------------------------------
  # 국가별 접근 제한 없음

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  #--------------------------------------------------------------------------
  # 5-6. HTTPS / ACM 인증서 설정
  #--------------------------------------------------------------------------
  # 버지니아 북부 ACM 인증서 연결

  viewer_certificate {
    acm_certificate_arn      = var.certificate_arn
    ssl_support_method       = "sni-only"
    minimum_protocol_version = "TLSv1.2_2025"
  }

  tags = merge(var.tags, {
    Name = "${var.name_prefix}-cloudfront"
  })
}


#------------------------------------------------------------------------------
# 6. CloudFront Free Pricing Plan
#------------------------------------------------------------------------------
# CloudFront 및 AWS WAF를 Free Plan에 연결
# Destroy 시 구독 해지 후 CloudFront 삭제

resource "aws_pricingplanmanager_subscription" "cloudfront" {
  provider = aws.virginia

  plan_family = "CloudFront"
  plan_tier   = "FREE"

  # 현재 생성된 CloudFront 및 WAF ARN 자동 참조
  resource_arns = [
    aws_cloudfront_distribution.web.arn,
    aws_wafv2_web_acl.web.arn
  ]
}


#------------------------------------------------------------------------------
# 7. S3 Bucket Policy
#------------------------------------------------------------------------------
# 현재 생성된 CloudFront Distribution만 승인 이미지 조회 허용
# 기존 S3 Public Access Block 설정 유지

data "aws_iam_policy_document" "cloudfront_images" {

  statement {
    sid    = "AllowCloudFrontReadApprovedImages"
    effect = "Allow"

    # CloudFront 서비스에만 접근 권한 부여
    principals {
      type        = "Service"
      identifiers = ["cloudfront.amazonaws.com"]
    }

    actions = [
      "s3:GetObject"
    ]

    # 관리자 승인 완료된 이미지 경로만 허용
    resources = [
      "${var.bucket_arn}/approved/*"
    ]

    # 해당 CloudFront Distribution에서 전달된 요청만 허용
    condition {
      test     = "StringEquals"
      variable = "AWS:SourceArn"

      values = [
        aws_cloudfront_distribution.web.arn
      ]
    }
  }
}


#------------------------------------------------------------------------------
# 8. S3 Bucket Policy 적용
#------------------------------------------------------------------------------

resource "aws_s3_bucket_policy" "cloudfront_images" {
  bucket = var.bucket_name
  policy = data.aws_iam_policy_document.cloudfront_images.json

  # Free Plan 연결 완료 후 S3 접근 권한 적용
  depends_on = [
    aws_pricingplanmanager_subscription.cloudfront
  ]
}
