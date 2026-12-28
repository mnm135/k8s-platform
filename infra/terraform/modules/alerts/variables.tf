variable "name" {
  description = "Prefix of the topic and of the alarms that may publish to it (for example k8s-platform-dev)."
  type        = string
}

variable "email" {
  description = "Address that receives the alarms, after its owner confirms the subscription. Not committed; kept in the Terraform state."
  type        = string
  sensitive   = true

  validation {
    condition     = can(regex("^[^@[:space:]]+@[^@[:space:]]+\\.[^@[:space:]]+$", var.email))
    error_message = "email must be one e-mail address."
  }
}
