# The reusable tagged auth key is provisioned once outside Terraform.
# Only its name/ARN pattern is in code; the value never enters Terraform state.
resource "aws_iam_role_policy" "bastion_tailscale_auth" {
  name = "SOL-bastion-tailscale-auth"
  role = module.iam.bastion_role_name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["secretsmanager:GetSecretValue"]
      Resource = "arn:aws:secretsmanager:${var.aws_region}:${var.aws_account_id}:secret:soldesk/tailscale/aws-router-auth-key-??????"
    }]
  })
}
