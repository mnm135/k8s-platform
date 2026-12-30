variable "account_id" {
  description = "AWS account this stack may run against (workloads-dev). Set TF_VAR_account_id; not committed."
  type        = string
}

variable "alert_email" {
  description = "Address that receives CloudWatch alarms. Comes from the DEV_BASE_TF_VARS secret; not committed."
  type        = string
  sensitive   = true
}

variable "notification_email" {
  description = "Address that receives the e-mails about finished orders. Comes from the DEV_BASE_TF_VARS secret; not committed."
  type        = string
  sensitive   = true
}
