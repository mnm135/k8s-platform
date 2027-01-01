variable "name" {
  description = "Name of the cluster (for example k8s-platform-dev)."
  type        = string
}

variable "kubernetes_version" {
  description = "Kubernetes minor version of the control plane. Raise it one minor version at a time."
  type        = string

  validation {
    condition     = can(regex("^1\\.[0-9]{2}$", var.kubernetes_version))
    error_message = "kubernetes_version must be a minor version, for example 1.36."
  }
}

variable "node_ami_release_version" {
  description = "Release of the EKS optimized AL2023 arm64 AMI. Must belong to kubernetes_version."
  type        = string

  validation {
    condition     = startswith(var.node_ami_release_version, "${var.kubernetes_version}.")
    error_message = "node_ami_release_version must be a release for kubernetes_version."
  }
}

variable "addon_versions" {
  description = "Exact add-on versions. Defaults for a Kubernetes version: aws eks describe-addon-versions."
  type = object({
    coredns                = string
    eks_pod_identity_agent = string
    kube_proxy             = string
    metrics_server         = string
    vpc_cni                = string
  })
}

variable "vpc_id" {
  description = "ID of the VPC."
  type        = string
}

variable "private_subnet_ids" {
  description = "Private subnets for the nodes, pods and control plane interfaces, one per Availability Zone."
  type        = list(string)

  validation {
    condition     = length(var.private_subnet_ids) >= 2
    error_message = "EKS needs private subnets in at least two Availability Zones."
  }
}

variable "api_access_ipv4" {
  description = "The one IPv4 address that may reach the public API endpoint. null: the endpoint is private only."
  type        = string
  default     = null

  validation {
    condition     = var.api_access_ipv4 == null || can(cidrnetmask("${var.api_access_ipv4}/32"))
    error_message = "api_access_ipv4 must be a single IPv4 address without a mask."
  }
}

variable "admin_role_arn" {
  description = "IAM role with full access to the cluster."
  type        = string
}

variable "viewer_role_arn" {
  description = "IAM role that may read namespaced objects except Secrets."
  type        = string
}

variable "system_node_instance_type" {
  description = "arm64 instance type of the fixed node group, which runs Karpenter and the platform controllers."
  type        = string
  default     = "t4g.medium"
}
