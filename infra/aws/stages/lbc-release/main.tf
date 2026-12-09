# SOL-EKS의 실제 API 주소와 CA를 사용한다.
data "aws_eks_cluster" "sol" {
  name = "SOL-EKS"
}

provider "helm" {
  kubernetes = {
    host                   = data.aws_eks_cluster.sol.endpoint
    cluster_ca_certificate = base64decode(data.aws_eks_cluster.sol.certificate_authority[0].data)

    exec = {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--region", "ap-northeast-2", "--cluster-name", data.aws_eks_cluster.sol.name]
    }
  }
}

# CloudShell에서 설치한 릴리스의 이름, 차트 버전, 서비스 계정을 유지한다.
resource "helm_release" "lbc" {
  name       = "aws-load-balancer-controller"
  namespace  = "kube-system"
  repository = "https://aws.github.io/eks-charts"
  chart      = "aws-load-balancer-controller"
  version    = "3.6.3"
  wait       = true
  timeout    = 300

  values = [yamlencode({
    clusterName = data.aws_eks_cluster.sol.name
    region      = "ap-northeast-2"
    vpcId       = data.aws_eks_cluster.sol.vpc_config[0].vpc_id
    serviceAccount = {
      create = true
      name   = "aws-load-balancer-controller"
    }
  })]

  lifecycle {
    prevent_destroy = true
  }
}

# 기존 Helm 릴리스를 Terraform 상태에 연결한다.
#import {
#  to = helm_release.lbc
#  id = "kube-system/aws-load-balancer-controller"
#}
