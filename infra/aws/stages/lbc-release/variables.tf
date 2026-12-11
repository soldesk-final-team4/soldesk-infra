variable "kubeconfig_path" {
  description = "Kubeconfig path for EKS API access"
  type        = string
}

variable "kubeconfig_context" {
  description = "Kubernetes context"
  type        = string
  default     = "sol-eks"
}
