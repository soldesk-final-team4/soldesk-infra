###############################################################################
# SOL Dining - Reservation Notification Resource Imports
###############################################################################

# 1. EventBridge Bus
import {
  to = module.reservation_notification.aws_cloudwatch_event_bus.reservation
  id = "SOL-LAB-ReservationBus"
}

# 2. EventBridge Rule
import {
  to = module.reservation_notification.aws_cloudwatch_event_rule.reservation_approved
  id = "SOL-LAB-ReservationBus/SOL-LAB-ReservationApproved"
}

# 3. EventBridge Target
import {
  to = module.reservation_notification.aws_cloudwatch_event_target.reservation_notification
  id = "SOL-LAB-ReservationBus/SOL-LAB-ReservationApproved/Id38d30dfa-9915-44f5-9f8b-1c95c3ddaa40"
}

# 4. Lambda Function
import {
  to = module.reservation_notification.aws_lambda_function.reservation_notification
  id = "SOL-LAB-ReservationNotification"
}

# 5. Lambda Execution Role
import {
  to = module.reservation_notification.aws_iam_role.notification
  id = "SOL-LAB-NotificationRole"
}

# 6. Lambda Basic Execution Policy Attachment
import {
  to = module.reservation_notification.aws_iam_role_policy_attachment.lambda_basic
  id = "SOL-LAB-NotificationRole/arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"
}

# 7. Lambda Inline Policy
import {
  to = module.reservation_notification.aws_iam_role_policy.notification_access
  id = "SOL-LAB-NotificationRole:SOL-LAB-NotificationAccess"
}

# 8. EventBridge Invocation Role
import {
  to = module.reservation_notification.aws_iam_role.eventbridge_invoke
  id = "Amazon_EventBridge_Invoke_Lambda_1449499542"
}

# 9. EventBridge Invocation Policy
import {
  to = module.reservation_notification.aws_iam_policy.eventbridge_invoke
  id = "arn:aws:iam::350353785437:policy/service-role/Amazon_EventBridge_Invoke_Lambda_1449499542"
}

# 10. EventBridge Policy Attachment
import {
  to = module.reservation_notification.aws_iam_role_policy_attachment.eventbridge_invoke
  id = "Amazon_EventBridge_Invoke_Lambda_1449499542/arn:aws:iam::350353785437:policy/service-role/Amazon_EventBridge_Invoke_Lambda_1449499542"
}
