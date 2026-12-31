variable "github_oidc_subject_prefix" {
  description = "Start of the OIDC sub claim of this repository's workflows (immutable form, see the bootstrap stack)."
  type        = string

  validation {
    condition     = can(regex("^repo:[^/]+@[0-9]+/[^/]+@[0-9]+$", var.github_oidc_subject_prefix))
    error_message = "Use the immutable form repo:<owner>@<owner-id>/<repo>@<repo-id>."
  }
}
