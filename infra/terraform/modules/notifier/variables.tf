variable "name" {
  description = "Prefix of every name (for example k8s-platform-dev)."
  type        = string
}

variable "event_bus_name" {
  description = "Event bus with the OrderCompleted events."
  type        = string
}

variable "image_uri" {
  description = "Image of the function in ECR of the same account and region, with its tag."
  type        = string

  validation {
    condition     = can(regex("^[0-9]{12}\\.dkr\\.ecr\\.[a-z0-9-]+\\.amazonaws\\.com/notifier:sha-[0-9a-f]{7}$", var.image_uri))
    error_message = "image_uri must be the notifier image in ECR with a sha-<commit> tag."
  }
}

variable "sender" {
  description = "Address that e-mails are sent from. Its domain must be a verified SES identity."
  type        = string

  validation {
    condition     = can(regex("^[^@[:space:]]+@[^@[:space:]]+$", var.sender))
    error_message = "sender must be one e-mail address."
  }
}

variable "recipient" {
  description = "Address that receives the e-mails, verified in SES while it is in the sandbox. Not committed; kept in the Terraform state."
  type        = string
  sensitive   = true

  validation {
    condition     = can(regex("^[^@*?[:space:]]+@[^@*?[:space:]]+\\.[^@*?[:space:]]+$", var.recipient))
    error_message = "recipient must be one e-mail address, without wildcards."
  }
}

variable "send_emails" {
  description = "Switch for the e-mails. When false, the events of finished orders are dropped, not kept for later."
  type        = bool
  default     = true
}

variable "log_retention_days" {
  description = "Days to keep the log of the function."
  type        = number
  default     = 7
}

variable "alarm_topic_arn" {
  description = "SNS topic that receives the alarms."
  type        = string
}
