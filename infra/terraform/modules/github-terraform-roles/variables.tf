variable "env" {
  description = "Environment of the account (dev or prod). Picks the state prefix envs/<env>/."
  type        = string

  validation {
    condition     = contains(["dev", "prod"], var.env)
    error_message = "env must be dev or prod."
  }
}

variable "github_oidc_subject_prefix" {
  description = "Start of the OIDC sub claim of this repository's workflows (immutable form, see the bootstrap stack)."
  type        = string

  validation {
    condition     = can(regex("^repo:[^/]+@[0-9]+/[^/]+@[0-9]+$", var.github_oidc_subject_prefix))
    error_message = "Use the immutable form repo:<owner>@<owner-id>/<repo>@<repo-id>."
  }
}

variable "apply_environment" {
  description = "GitHub Actions environment whose jobs may assume the apply role."
  type        = string
}

variable "state_bucket_arn" {
  description = "ARN of the Terraform state bucket in the management account."
  type        = string
}

variable "state_kms_key_arn" {
  description = "ARN of the KMS key of the state bucket (management account)."
  type        = string
}
