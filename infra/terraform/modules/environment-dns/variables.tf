variable "zone_name" {
  description = "Subdomain of this environment, for example dev.example.com. The parent zone has to delegate it."
  type        = string

  validation {
    condition     = can(regex("^([a-z0-9]([a-z0-9-]*[a-z0-9])?\\.){2,}[a-z]{2,}$", var.zone_name))
    error_message = "zone_name must be a subdomain in lower case without a trailing dot, for example dev.example.com."
  }
}
