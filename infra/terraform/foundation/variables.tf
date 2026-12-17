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

variable "workloads_prod_account_id" {
  description = "ID of the existing account (project aws-k8s-platform) adopted as workloads-prod. Not committed."
  type        = string

  validation {
    condition     = can(regex("^[0-9]{12}$", var.workloads_prod_account_id))
    error_message = "workloads_prod_account_id must be a 12-digit AWS account ID."
  }
}

variable "workloads_account_emails" {
  description = "Root e-mail address of each workloads account. Only used when an account is created (dev); prod is imported. Not committed."
  type = object({
    dev  = string
    prod = string
  })
  sensitive = true

  validation {
    condition = (
      lower(trimspace(var.workloads_account_emails.dev)) !=
      lower(trimspace(var.workloads_account_emails.prod))
    )
    error_message = "workloads_account_emails: dev and prod need different e-mail addresses."
  }
}
