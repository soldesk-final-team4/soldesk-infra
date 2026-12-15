# 관리자가 실제 배포 역할에서 확인한 두 인라인 정책의 이름과 문서를 입력한다.
variable "controller_policy" {
  type = object({
    name     = string
    document = string
  })
}

variable "persistent_state_policy" {
  type = object({
    name     = string
    document = string
  })
}

locals {
  deploy_role = "GitHubActions-Terraform-Role"
}

# Controller IAM 및 Pod Identity 생성에 사용한 배포 권한
resource "aws_iam_role_policy" "controller" {
  name   = var.controller_policy.name
  role   = local.deploy_role
  policy = var.controller_policy.document

  lifecycle {
    prevent_destroy = true
  }
}

# persistent 상태 파일과 잠금 파일에 대한 기존 접근 권한
resource "aws_iam_role_policy" "persistent_state" {
  name   = var.persistent_state_policy.name
  role   = local.deploy_role
  policy = var.persistent_state_policy.document

  lifecycle {
    prevent_destroy = true
  }
}

#import {
#  to = aws_iam_role_policy.controller
#  id = "${local.deploy_role}:${var.controller_policy.name}"
#}

#import {
#  to = aws_iam_role_policy.persistent_state
#  id = "${local.deploy_role}:${var.persistent_state_policy.name}"
#}
