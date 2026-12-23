variable "repository_name" {
  description = "Name of the ECR repository."
  type        = string
}

variable "github_oidc_subject_prefix" {
  description = "Start of the OIDC sub claim of this repository's workflows (immutable form, see the bootstrap stack)."
  type        = string

  validation {
    condition     = can(regex("^repo:[^/]+@[0-9]+/[^/]+@[0-9]+$", var.github_oidc_subject_prefix))
    error_message = "Use the immutable form repo:<owner>@<owner-id>/<repo>@<repo-id>."
  }
}

variable "keep_images" {
  description = "Number of released images (tags sha-*) to keep. Older ones expire, so it must cover every tag an environment may still run or roll back to."
  type        = number
  default     = 50

  validation {
    condition     = var.keep_images >= 10
    error_message = "keep_images must be at least 10, or a lifecycle run could delete an image that is still deployed."
  }
}
