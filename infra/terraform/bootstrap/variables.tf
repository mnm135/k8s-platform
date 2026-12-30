variable "account_id" {
  description = "AWS account this stack may run against (management account). Set TF_VAR_account_id; not committed."
  type        = string
}

variable "workloads_envs" {
  description = "Environments whose workloads-<env> account must exist and get state access. Set to [] only for the very first run, before foundation creates the accounts."
  type        = list(string)
  default     = ["dev", "prod"]

  validation {
    condition     = alltrue([for env in var.workloads_envs : contains(["dev", "prod"], env)])
    error_message = "workloads_envs may contain only dev and prod."
  }
}
