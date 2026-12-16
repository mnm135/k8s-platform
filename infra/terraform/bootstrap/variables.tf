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

variable "github_oidc_subject_prefix" {
  description = <<-EOT
    Start of the OIDC sub claim of this repository's workflows. The repository uses
    immutable subject claims (owner and repository IDs next to the names), so a
    repository deleted and recreated under the same name does not match. Read it with
    `gh api repos/<owner>/<repo>/actions/oidc/customization/sub` (sub_claim_prefix).
  EOT
  type        = string
  default     = "repo:mnm135@14141117/k8s-platform@1488690542"

  validation {
    condition     = can(regex("^repo:[^/]+@[0-9]+/[^/]+@[0-9]+$", var.github_oidc_subject_prefix))
    error_message = "Use the immutable form repo:<owner>@<owner-id>/<repo>@<repo-id>."
  }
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
