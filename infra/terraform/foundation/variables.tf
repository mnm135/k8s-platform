variable "account_id" {
  description = "AWS account this stack may run against (management account). Set TF_VAR_account_id; not committed."
  type        = string

  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "account_id must be a 12-digit AWS account ID."
  }
}

variable "region" {
  description = "Primary AWS region."
  type        = string
  default     = "eu-north-1"

  validation {
    condition     = contains(["eu-north-1", "us-east-1"], var.region)
    error_message = "Only eu-north-1 and us-east-1 are allowed (RegionFloor SCP, ADR 0019)."
  }
}

variable "owner" {
  description = "Value of the owner cost allocation tag."
  type        = string
  default     = "platform"
}

variable "workloads_prod_account_id" {
  description = "ID of the existing account (project aws-k8s-platform) adopted as workloads-prod. Not committed."
  type        = string

  validation {
    condition     = can(regex("^[0-9]{12}$", var.workloads_prod_account_id))
    error_message = "workloads_prod_account_id must be a 12-digit AWS account ID."
  }
}

variable "workloads_account_emails" {
  description = "Root e-mail address of each workloads account. Only used when an account is created (dev); prod is imported. Not committed."
  type = object({
    dev  = string
    prod = string
  })
  sensitive = true

  validation {
    condition = (
      lower(trimspace(var.workloads_account_emails.dev)) !=
      lower(trimspace(var.workloads_account_emails.prod))
    )
    error_message = "workloads_account_emails: dev and prod need different e-mail addresses."
  }
}

variable "platform_admin_users" {
  description = "Users in the platform-admins group (workloads accounts). Map of a neutral handle (admin-01, admin-02, ...) to an IAM Identity Center user ID. The handles appear in resource addresses in the public plan and stay fixed for a user; the IDs are not committed."
  type        = map(string)

  validation {
    condition     = length(var.platform_admin_users) > 0
    error_message = "platform_admin_users needs at least one user."
  }

  validation {
    condition     = alltrue([for handle in keys(var.platform_admin_users) : can(regex("^admin-[0-9]{2,3}$", handle))])
    error_message = "platform_admin_users: keys must be neutral handles such as admin-01 (they are published in the plan)."
  }

  validation {
    condition     = alltrue([for id in values(var.platform_admin_users) : can(regex("^([0-9a-f]{10}-)?[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", id))])
    error_message = "platform_admin_users: values must be Identity Center user IDs (UUIDs)."
  }
}

variable "management_admin_users" {
  description = "Users assigned directly to the management account (both permission sets). Map of a neutral handle (admin-01, admin-02, ...) to an IAM Identity Center user ID. The handles appear in resource addresses in the public plan and stay fixed for a user; the IDs are not committed."
  type        = map(string)

  validation {
    condition     = length(var.management_admin_users) > 0
    error_message = "management_admin_users needs at least one user."
  }

  validation {
    condition     = alltrue([for handle in keys(var.management_admin_users) : can(regex("^admin-[0-9]{2,3}$", handle))])
    error_message = "management_admin_users: keys must be neutral handles such as admin-01 (they are published in the plan)."
  }

  validation {
    condition     = alltrue([for id in values(var.management_admin_users) : can(regex("^([0-9a-f]{10}-)?[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", id))])
    error_message = "management_admin_users: values must be Identity Center user IDs (UUIDs)."
  }
}

variable "budget_alert_emails" {
  description = "E-mail addresses that receive AWS Budgets alerts. Not committed."
  type        = list(string)
  sensitive   = true

  validation {
    condition     = length(var.budget_alert_emails) > 0
    error_message = "budget_alert_emails needs at least one address."
  }
}

variable "monthly_budget_usd" {
  description = "Monthly cost budget for the whole organisation, in USD."
  type        = number
  default     = 20
}

variable "domain_name" {
  description = "Domain registered in Route 53 in the management account."
  type        = string
  default     = "emazik.dev"
}

variable "delegated_zones" {
  description = "Subdomains delegated to the workloads accounts: label below domain_name to the name servers of its zone (output zone_name_servers of envs/<env>/base)."
  type        = map(set(string))
  default = {
    dev = [
      "ns-1366.awsdns-42.org",
      "ns-1590.awsdns-06.co.uk",
      "ns-407.awsdns-50.com",
      "ns-880.awsdns-46.net",
    ]
  }

  validation {
    condition = alltrue(flatten([
      for label, servers in var.delegated_zones : [
        can(regex("^[a-z0-9]([a-z0-9-]*[a-z0-9])?$", label)),
        length(servers) == 4,
        [for server in servers : can(regex("^ns-[0-9]+\\.awsdns-[0-9]+\\.(com|net|org|co\\.uk)$", server))],
      ]
    ]))
    error_message = "Each entry needs a single label and the four Route 53 name servers of its zone, without a trailing dot."
  }
}

variable "trail_retention_days" {
  description = "Days the organisation trail keeps its log files in S3."
  type        = number
  default     = 365
}

variable "github_oidc_subject_prefix" {
  description = "Start of the OIDC sub claim of this repository's workflows (immutable form, same value as in the bootstrap stack)."
  type        = string
  default     = "repo:mnm135@14141117/k8s-platform@1488690542"

  validation {
    condition     = can(regex("^repo:[^/]+@[0-9]+/[^/]+@[0-9]+$", var.github_oidc_subject_prefix))
    error_message = "Use the immutable form repo:<owner>@<owner-id>/<repo>@<repo-id>."
  }
}
