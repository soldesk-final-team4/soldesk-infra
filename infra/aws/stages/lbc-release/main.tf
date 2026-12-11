#------------------------------------------------------------------------------
# EKS Cluster 정보 조회
#------------------------------------------------------------------------------

data "aws_eks_cluster" "sol" {
  name = "SOL-EKS"
}

#------------------------------------------------------------------------------
# Helm Provider
# 기존 Bootstrap에서 생성한 kubeconfig 사용
#------------------------------------------------------------------------------

provider "helm" {
  kubernetes = {
    config_path    = var.kubeconfig_path
    config_context = var.kubeconfig_context
  }
}

#------------------------------------------------------------------------------
# AWS Load Balancer Controller
#------------------------------------------------------------------------------

resource "helm_release" "lbc" {
  name       = "aws-load-balancer-controller"
  namespace  = "kube-system"
  repository = "https://aws.github.io/eks-charts"
  chart      = "aws-load-balancer-controller"
  version    = "3.6.3"

  wait    = true
  timeout = 300

  values = [yamlencode({
    clusterName = data.aws_eks_cluster.sol.name
    region      = "ap-northeast-2"
    vpcId       = data.aws_eks_cluster.sol.vpc_config[0].vpc_id

    serviceAccount = {
      create = true
      name   = "aws-load-balancer-controller"
    }
  })]
}
