###############################################################################
# WAS Pod가 쓰는 IAM 권한 (EKS Pod Identity)
# - S3: approved/* 이미지 읽기, 쓰기
# - Secrets Manager: 앱용 DB Secret 읽기
# - EventBridge: 예약 승인 이벤트 전송
# 전제: 클러스터에 "EKS Pod Identity Agent" 애드온이 설치되어 있어야 한다.
###############################################################################

resource "aws_iam_role" "was" {
  name = "${var.name_prefix}-WAS-PodRole"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "pods.eks.amazonaws.com" }
      Action    = ["sts:AssumeRole", "sts:TagSession"]
    }]
  })

  tags = var.tags
}

resource "aws_iam_role_policy" "was" {
  name = "${var.name_prefix}-WAS-Access"
  role = aws_iam_role.was.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "ApprovedFoodImages"
        Effect   = "Allow"
        Action   = ["s3:PutObject", "s3:GetObject"]
        Resource = "arn:aws:s3:::${var.image_bucket_name}/approved/*"
      },
      {
        Sid      = "ApplicationDBSecrets"
        Effect   = "Allow"
        Action   = ["secretsmanager:GetSecretValue"]
        Resource = var.db_secret_arns
      },
      {
        Sid      = "ReadDBFailoverState"
        Effect   = "Allow"
        Action   = ["ssm:GetParameter"]
        Resource = var.db_failover_state_parameter_arn
      },
      {
        Sid      = "PublishReservationApprovalEvents"
        Effect   = "Allow"
        Action   = ["events:PutEvents"]
        Resource = "arn:aws:events:ap-northeast-2:350353785437:event-bus/SOL-LAB-ReservationBus"
      },
    ]
  })
}

resource "aws_eks_pod_identity_association" "was" {
  cluster_name    = var.eks_cluster_name
  namespace       = var.namespace
  service_account = var.service_account_name
  role_arn        = aws_iam_role.was.arn
}
