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

  # Terraform 실행 주체의 자동 관리자 등록 비활성화
  enable_cluster_creator_admin_permissions = false

  access_entries = {

    # GitHub Actions 관리자 권한
    cluster_creator = {
      principal_arn = var.eks_admin_role_arn
      type          = "STANDARD"

      policy_associations = {
        admin = {
          policy_arn = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"

          access_scope = {
            type = "cluster"
          }
        }
      }
    }

    # AWS 콘솔 사용자 조회 권한
    user1 = {
      principal_arn = "arn:aws:iam::350353785437:user/user1"
      type          = "STANDARD"

      policy_associations = {
        view = {
          policy_arn = "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy"

          access_scope = {
            type = "cluster"
          }
        }
      }
    }
  }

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
  # Worker Node 간 WEB Pod HTTP 통신 허용
  node_security_group_additional_rules = {
    ingress_self_web_http = {
      description = "Allow HTTP traffic between EKS worker nodes"
      protocol    = "tcp"
      from_port   = 80
      to_port     = 80
      type        = "ingress"
      self        = true
    }
  }
  addons = {
    vpc-cni = {
      before_compute = true
    }

    kube-proxy             = {}
    coredns                = {}
    eks-pod-identity-agent = {}

    # HPA CPU / Memory Metrics 수집
    metrics-server = {
      most_recent = true
    }
  }

  eks_managed_node_groups = {
    application = {

      # Node Group 이름
      name            = "${var.cluster_name}-Application-NG"
      use_name_prefix = true

      vpc_security_group_ids = [
        var.eks_node_security_group_id
      ]

      # Launch Template 이름
      launch_template_name            = "${var.cluster_name}-Application-LT"
      launch_template_use_name_prefix = true

      # Worker Node의 Name 태그
      launch_template_tags = {
        Name = "${var.cluster_name}-WorkerNode"
      }

      # Worker Node 설정
      ami_type       = "AL2023_x86_64_STANDARD"
      instance_types = ["t3.medium"]
      capacity_type  = "ON_DEMAND"

      min_size     = 2
      desired_size = 2
      max_size     = 3

      # IAM Role
      iam_role_name            = "${var.cluster_name}-NodeGroup-Role"
      iam_role_use_name_prefix = false
    }
  }

  # Bastion에서 EKS Private API 접근 허용 (Argo CD 자동설치용)
  security_group_additional_rules = {
    ingress_bastion_https = {
      description              = "EKS API access from Bastion"
      protocol                 = "tcp"
      from_port                = 443
      to_port                  = 443
      type                     = "ingress"
      source_security_group_id = var.bastion_security_group_id
    }
  }
}
