variable "workload_namespace" {
  description = "Kubernetes namespace for the reservation WEB and WAS"
  type        = string
  default     = "food-lab"
}
variable "cluster_name" {
  description = "EKS cluster name"
  type        = string
}

variable "kubernetes_version" {
  description = "EKS Kubernetes version"
  type        = string
}

variable "vpc_id" {
  description = "VPC ID for the EKS cluster"
  type        = string
}

variable "private_subnet_ids" {
  description = "Private subnet IDs in at least two availability zones"
  type        = list(string)
}

variable "api_access_cidrs" {
  description = "CIDRs allowed to reach the public Kubernetes API endpoint"
  type        = list(string)
}
# -----------------------------------------------------------------------------
# EKS Cluster
# -----------------------------------------------------------------------------




# -----------------------------------------------------------------------------
# EKS Network
# -----------------------------------------------------------------------------

# -----------------------------------------------------------------------------
# EKS Cluster
# -----------------------------------------------------------------------------



# -----------------------------------------------------------------------------
# EKS Network
# -----------------------------------------------------------------------------
