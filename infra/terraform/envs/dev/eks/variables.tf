variable "account_id" {
  description = "AWS account this stack may run against (workloads-dev). Set TF_VAR_account_id; not committed."
  type        = string

  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "account_id must be a 12-digit AWS account ID."
  }
}

variable "api_public_access_cidrs" {
  description = "Ranges that may reach the public API endpoint. make aws-up passes the current address of the laptop; empty means private only."
  type        = list(string)
  default     = []
}
