variable "account_id" {
  description = "AWS account this stack may run against (workloads-dev). Set TF_VAR_account_id; not committed."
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
    condition     = var.region == "eu-north-1"
    error_message = "Workloads accounts use eu-north-1; us-east-1 only allows global services (RegionFloor SCP)"
  }
}

variable "owner" {
  description = "Value of the owner cost allocation tag."
  type        = string
  default     = "platform"
}

variable "github_oidc_subject_prefix" {
  description = "Start of the OIDC sub claim of this repository's workflows (immutable form, same value as in the bootstrap stack)."
  type        = string
  default     = "repo:mnm135@14141117/k8s-platform@1488690542"
}

variable "alert_email" {
  description = "Address that receives CloudWatch alarms. Comes from the DEV_BASE_TF_VARS secret; not committed."
  type        = string
  sensitive   = true
}

variable "notification_email" {
  description = "Address that receives the e-mails about finished orders. Comes from the DEV_BASE_TF_VARS secret; not committed."
  type        = string
  sensitive   = true
}
