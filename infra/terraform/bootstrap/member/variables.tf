variable "env" {
  description = "Workloads environment of the account (dev or prod)."
  type        = string

  validation {
    condition     = contains(["dev", "prod"], var.env)
    error_message = "env must be dev or prod."
  }
}

variable "account_id" {
  description = "Workloads account this stack may run against. Set by bootstrap-member.sh; not committed."
  type        = string

  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "account_id must be a 12-digit AWS account ID."
  }
}

variable "management_account_id" {
  description = "Management account, whose roles get access to this account. Set by bootstrap-member.sh; not committed."
  type        = string

  validation {
    condition     = can(regex("^[0-9]{12}$", var.management_account_id))
    error_message = "management_account_id must be a 12-digit AWS account ID."
  }
}

variable "region" {
  description = "Primary AWS region."
  type        = string
  default     = "eu-north-1"

  validation {
    condition     = var.region == "eu-north-1"
    error_message = "Workloads accounts use eu-north-1; us-east-1 only allows global services (RegionFloor SCP, ADR 0019)."
  }
}

variable "owner" {
  description = "Value of the owner cost allocation tag."
  type        = string
  default     = "platform"
}

variable "adopt_existing_access_role" {
  description = <<-EOT
    Import an existing OrganizationAccountAccessRole instead of creating one.
    Accounts created by CreateAccount (workloads-dev) have it; the account
    adopted from the project sign-up (workloads-prod) does not. null picks by env.
  EOT
  type        = bool
  default     = null
}
