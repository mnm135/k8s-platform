variable "repositories" {
  description = "ECR repositories by name. lambda = true: Lambda functions of this account may use the images."
  type = map(object({
    lambda = optional(bool, false)
  }))
}

variable "github_oidc_subject_prefix" {
  description = "Start of the OIDC sub claim of this repository's workflows (immutable form, see the bootstrap stack)."
  type        = string

  validation {
    condition     = can(regex("^repo:[^/]+@[0-9]+/[^/]+@[0-9]+$", var.github_oidc_subject_prefix))
    error_message = "Use the immutable form repo:<owner>@<owner-id>/<repo>@<repo-id>."
  }
}
