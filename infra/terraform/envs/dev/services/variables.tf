variable "account_id" {
  description = "AWS account this stack may run against (workloads-dev). Set TF_VAR_account_id; not committed."
  type        = string
}

variable "notification_email" {
  description = "Address that receives the e-mails about finished orders. env.sh reads it from SES; not committed."
  type        = string
  sensitive   = true
}

variable "send_emails" {
  description = "Switch for the e-mails about finished orders (TF_VAR_send_emails=false). When false, the events of finished orders are dropped, not kept for later."
  type        = bool
  default     = true
}
