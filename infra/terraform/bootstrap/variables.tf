variable "account_id" {
  description = "AWS account this stack may run against (management account). Set TF_VAR_account_id; not committed."
  type        = string

  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "account_id must be a 12-digit AWS account ID."
  }
}

variable "region" {
  description = "Primary AWS region."
  type        = string
  default     = "eu-north-1"

  validation {
    condition     = contains(["eu-north-1", "us-east-1"], var.region)
    error_message = "Only eu-north-1 and us-east-1 are allowed (RegionFloor SCP, ADR 0019)."
  }
}

variable "owner" {
  description = "Value of the owner cost allocation tag."
  type        = string
  default     = "platform"
}

variable "github_repository" {
  description = "GitHub repository (owner/name) whose workflows may assume the CI roles."
  type        = string
  default     = "mnm135/k8s-platform"
}

variable "github_apply_environment" {
  description = "GitHub Actions environment that guards terraform apply (required reviewer)."
  type        = string
  default     = "aws-foundation"
}

variable "state_noncurrent_days" {
  description = "Days to keep old versions of state files before they expire."
  type        = number
  default     = 90
}
