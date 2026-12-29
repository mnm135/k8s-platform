output "region" {
  description = "Primary region of the foundation stack."
  value       = local.region
}

output "workloads_ou_id" {
  description = "ID of the Workloads organizational unit."
  value       = aws_organizations_organizational_unit.workloads.id
}

output "workloads_account_ids" {
  description = "Account ID of each workloads account (redacted in CI logs)."
  value       = { for env, account in aws_organizations_account.workloads : env => account.id }
}
