output "role_arn" {
  description = "WAS Pod IAM Role ARN"
  value       = aws_iam_role.was.arn
}
