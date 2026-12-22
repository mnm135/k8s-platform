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
    aws_ebs_csi_driver     = string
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

variable "api_public_access_cidrs" {
  description = "Ranges that may reach the public API endpoint. Empty: the endpoint is private only."
  type        = list(string)
  default     = []

  validation {
    condition = alltrue([
      for cidr in var.api_public_access_cidrs :
      can(cidrnetmask(cidr)) && try(tonumber(split("/", cidr)[1]) >= 24, false)
    ])
    error_message = "api_public_access_cidrs must be IPv4 ranges of /24 or smaller."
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

variable "log_retention_days" {
  description = "Days to keep the control plane logs in CloudWatch."
  type        = number
  default     = 7
}
