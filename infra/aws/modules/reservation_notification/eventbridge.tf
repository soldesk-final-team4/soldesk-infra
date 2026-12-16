###############################################################################
# SOL Dining - Reservation Notification
# EventBridge Bus / Rule / Target
###############################################################################

# 예약 이벤트 전용 Bus
resource "aws_cloudwatch_event_bus" "reservation" {
  name = "SOL-LAB-ReservationBus"
}

# 사장님이 예약을 승인한 경우에만 이벤트 전달
resource "aws_cloudwatch_event_rule" "reservation_approved" {
  name           = "SOL-LAB-ReservationApproved"
  event_bus_name = aws_cloudwatch_event_bus.reservation.name
  state          = "ENABLED"

  event_pattern = jsonencode({
    source        = ["sol.dining.reservation"]
    "detail-type" = ["ReservationApproved"]

    detail = {
      previous_status = ["PENDING"]
      status          = ["APPROVED"]
    }
  })
}

# 기존 예약 알림 Lambda 호출
resource "aws_cloudwatch_event_target" "reservation_notification" {
  event_bus_name = aws_cloudwatch_event_bus.reservation.name
  rule           = aws_cloudwatch_event_rule.reservation_approved.name
  target_id      = "Id38d30dfa-9915-44f5-9f8b-1c95c3ddaa40"

  arn      = aws_lambda_function.reservation_notification.arn
  role_arn = aws_iam_role.eventbridge_invoke.arn
}
