variable "domain" {
  description = "Domain that e-mails are sent from, for example dev.example.com."
  type        = string
}

variable "zone_id" {
  description = "Hosted zone of the domain, for the DKIM and DMARC records."
  type        = string
}

variable "recipient" {
  description = "The only address that gets e-mails while SES is in the sandbox, after its owner opens the link from AWS. Not committed; kept in the Terraform state."
  type        = string
  sensitive   = true

  validation {
    condition     = can(regex("^[^@[:space:]]+@[^@[:space:]]+\\.[^@[:space:]]+$", var.recipient))
    error_message = "recipient must be one e-mail address."
  }
}
