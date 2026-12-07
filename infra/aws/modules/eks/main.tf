# -----------------------------------------------------------------------------
# EKS Cluster and Managed Node Group
# -----------------------------------------------------------------------------

module "cluster" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 21.0"

  name               = var.cluster_name
  kubernetes_version = var.kubernetes_version

  vpc_id     = var.vpc_id
  subnet_ids = var.private_subnet_ids

  endpoint_private_access      = true
  endpoint_public_access       = true
  endpoint_public_access_cidrs = var.api_access_cidrs

  enable_cluster_creator_admin_permissions = true

  # EKS Cluster IAM Role
  iam_role_name            = "${var.cluster_name}-Cluster-Role"
  iam_role_use_name_prefix = false

  # 별도 고객 관리형 KMS Key 생성 비활성화
  create_kms_key           = false
  encryption_config        = null
  attach_encryption_policy = false

  # EKS Security Group 네이밍
  security_group_name            = "${var.cluster_name}-Cluster-SG"
  security_group_use_name_prefix = false

  node_security_group_name            = "${var.cluster_name}-ManagedNode-SG"
  node_security_group_use_name_prefix = false

  addons = {
    vpc-cni = {
      before_compute = true
    }
    kube-proxy             = {}
    coredns                = {}
    eks-pod-identity-agent = {}
  }

  eks_managed_node_groups = {
    application = {

      # Node Group 이름
      name            = "${var.cluster_name}-Application-NG"
      use_name_prefix = false

      vpc_security_group_ids = [
        var.eks_node_security_group_id
      ]

      # Launch Template 이름
      launch_template_name            = "${var.cluster_name}-Application-LT"
      launch_template_use_name_prefix = false

      # Worker Node의 Name 태그
      launch_template_tags = {
        Name = "${var.cluster_name}-WorkerNode"
      }

      # Worker Node 설정
      ami_type       = "AL2023_x86_64_STANDARD"
      instance_types = ["t3.small"]
      capacity_type  = "ON_DEMAND"

      min_size     = 2
      desired_size = 2
      max_size     = 3

      # IAM Role
      iam_role_name            = "${var.cluster_name}-NodeGroup-Role"
      iam_role_use_name_prefix = false
    }
  }
}
