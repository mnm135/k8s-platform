variable "name" {
  description = "Name of the VPC and prefix of everything in it (for example k8s-platform-dev). Other stacks look the VPC up by this Name tag."
  type        = string
}

variable "cluster_name" {
  description = "Name of the EKS cluster that will use the private subnets (value of the karpenter.sh/discovery tag)."
  type        = string
}

variable "vpc_cidr" {
  description = "IPv4 range of the VPC. Must be a /16: the subnet layout is derived from it."
  type        = string

  validation {
    condition     = can(cidrnetmask(var.vpc_cidr)) && endswith(var.vpc_cidr, "/16")
    error_message = "vpc_cidr must be a valid IPv4 /16 range, for example 10.10.0.0/16."
  }
}

variable "azs" {
  description = "Availability Zones to use. EKS, ALB and RDS subnet groups need at least two; the layout has room for three."
  type        = list(string)

  validation {
    condition     = length(var.azs) >= 2 && length(var.azs) <= 3 && length(distinct(var.azs)) == length(var.azs)
    error_message = "azs must name two or three different Availability Zones."
  }
}

variable "nat_gateway_per_az" {
  description = "true: one NAT gateway per zone (prod). false: one shared NAT gateway in the first zone (dev), cheaper but a single point of failure for outbound traffic."
  type        = bool
}

variable "flow_logs_bucket_name" {
  description = "Name of the S3 bucket for VPC Flow Logs (globally unique)."
  type        = string
}

variable "flow_logs_retention_days" {
  description = "Days to keep flow logs."
  type        = number
  default     = 7
}
