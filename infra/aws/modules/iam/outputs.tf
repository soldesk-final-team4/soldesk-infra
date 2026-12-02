#------------------------------------------------------------------------------
# Bastion IAM Outputs
#------------------------------------------------------------------------------

output "bastion_role_name" {
  description = "Bastion IAM Role Name"
  value       = aws_iam_role.bastion.name
}

output "bastion_role_arn" {
  description = "Bastion IAM Role ARN"
  value       = aws_iam_role.bastion.arn
}

output "bastion_instance_profile_name" {
  description = "Bastion Instance Profile Name"
  value       = aws_iam_instance_profile.bastion.name

  depends_on = [
    aws_iam_role_policy_attachment.bastion_ssm,
    aws_iam_role_policy.bastion_rds_secret
  ]
}




#------------------------------------------------------------------------------
# Cognito Lambda IAM Outputs
#------------------------------------------------------------------------------

output "cognito_lambda_role_arn" {
  description = "Cognito Post Confirmation Lambda Role ARN"
  value       = aws_iam_role.cognito_lambda.arn

  depends_on = [
    aws_iam_role_policy_attachment.cognito_lambda_logs
  ]
}
