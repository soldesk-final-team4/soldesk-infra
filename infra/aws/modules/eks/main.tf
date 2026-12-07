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

  addons = {
    vpc-cni = {
      before_compute = true
    }
    kube-proxy = {}
    coredns    = {}
  }

  eks_managed_node_groups = {
    application = {
      ami_type       = "AL2023_x86_64_STANDARD"
      instance_types = ["t3.small"]
      capacity_type  = "ON_DEMAND"

      min_size     = 2
      desired_size = 2
      max_size     = 3
    }
  }
}
# -----------------------------------------------------------------------------
# WEB Service - reservation-web
# -----------------------------------------------------------------------------

resource "kubernetes_service_v1" "reservation_web" {
  metadata {
    name      = "reservation-web"
    namespace = var.workload_namespace
  }

  spec {
    type = "ClusterIP"

    selector = {
      app = "reservation-web"
    }

    port {
      protocol    = "TCP"
      port        = 80
      target_port = "http"
    }
  }
}

# -----------------------------------------------------------------------------
# WAS Service - reservation-was
# -----------------------------------------------------------------------------

resource "kubernetes_service_v1" "reservation_was" {
  metadata {
    name      = "reservation-was"
    namespace = var.workload_namespace
  }

  spec {
    type = "ClusterIP"

    selector = {
      app = "reservation-was"
    }

    port {
      protocol    = "TCP"
      port        = 80
      target_port = "http"
    }
  }
}

# -----------------------------------------------------------------------------
# WAS Service - was
# -----------------------------------------------------------------------------

resource "kubernetes_service_v1" "was" {
  metadata {
    name      = "was"
    namespace = var.workload_namespace
  }

  spec {
    type = "ClusterIP"

    selector = {
      app = "reservation-was"
    }

    port {
      protocol    = "TCP"
      port        = 8000
      target_port = "8000"
    }
  }
}
