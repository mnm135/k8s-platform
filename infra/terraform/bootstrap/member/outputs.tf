output "organization_access_role_arn" {
  description = "Role the foundation apply role assumes in this account."
  value       = aws_iam_role.organization_access.arn
}

output "foundation_read_role_arn" {
  description = "Role foundation plan assumes in this account."
  value       = aws_iam_role.foundation_read.arn
}
