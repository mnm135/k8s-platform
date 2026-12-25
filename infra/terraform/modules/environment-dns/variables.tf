variable "zone_name" {
  description = "Subdomain of this environment, for example dev.example.com. The parent zone has to delegate it."
  type        = string

  validation {
    condition     = can(regex("^([a-z0-9]([a-z0-9-]*[a-z0-9])?\\.){2,}[a-z]{2,}$", var.zone_name))
    error_message = "zone_name must be a subdomain in lower case without a trailing dot, for example dev.example.com."
  }
}

variable "app_hostname" {
  description = "Public name of the application, one label below zone_name. CloudFront and the internal load balancer both present a certificate for it."
  type        = string

  validation {
    condition = (
      endswith(var.app_hostname, ".${var.zone_name}") &&
      can(regex("^[a-z0-9]([a-z0-9-]*[a-z0-9])?$", trimsuffix(var.app_hostname, ".${var.zone_name}")))
    )
    error_message = "app_hostname must be exactly one label below zone_name."
  }
}
