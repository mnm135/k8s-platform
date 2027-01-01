variable "account_id" {
  description = "AWS account this stack may run against (workloads-dev). Set TF_VAR_account_id; not committed."
  type        = string
}

variable "api_access_ipv4" {
  description = "The one IPv4 address that may reach the public API endpoint. make aws-up passes the current address of the laptop; null means private only."
  type        = string
  default     = null
}
