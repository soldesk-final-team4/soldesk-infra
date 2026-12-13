
#------------------------------------------------------------------------------
# DNS Failover - Customer Managed IAM Policy
#------------------------------------------------------------------------------

resource "aws_iam_policy" "service_dns_dr" {
  name = "GitHubActions-ServiceDNS-Policy-DR"

  policy = file(
    "${path.module}/service-dns-policy.json"
  )

  lifecycle {
    prevent_destroy = true
  }
}

#------------------------------------------------------------------------------
# GitHub Actions Role - Policy Attachment
#------------------------------------------------------------------------------

resource "aws_iam_role_policy_attachment" "service_dns_dr" {
  role = "GitHubActions-Terraform-Role"

  policy_arn = aws_iam_policy.service_dns_dr.arn
}
