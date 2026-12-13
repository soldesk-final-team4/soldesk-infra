###############################################################################
# SOL Dining - Reservation Notification Outputs
###############################################################################

output "event_bus_name" {
  description = "Reservation EventBridge Bus name"
  value       = aws_cloudwatch_event_bus.reservation.name
}

output "event_bus_arn" {
  description = "Reservation EventBridge Bus ARN"
  value       = aws_cloudwatch_event_bus.reservation.arn
}

output "event_rule_arn" {
  description = "Reservation approval rule ARN"
  value       = aws_cloudwatch_event_rule.reservation_approved.arn
}

output "lambda_function_name" {
  description = "Reservation notification Lambda name"
  value       = aws_lambda_function.reservation_notification.function_name
}

output "lambda_function_arn" {
  description = "Reservation notification Lambda ARN"
  value       = aws_lambda_function.reservation_notification.arn
}

output "lambda_role_arn" {
  description = "Lambda execution role ARN"
  value       = aws_iam_role.notification.arn
}

output "eventbridge_role_arn" {
  description = "EventBridge invocation role ARN"
  value       = aws_iam_role.eventbridge_invoke.arn
}
