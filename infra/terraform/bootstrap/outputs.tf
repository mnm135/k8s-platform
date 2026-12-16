output "state_bucket" {
  description = "Name of the Terraform state bucket (pass as -backend-config=bucket=... to other stacks)."
  value       = aws_s3_bucket.state.bucket
}

output "state_kms_key_arn" {
  description = "ARN of the KMS key that encrypts the state bucket."
  value       = aws_kms_key.state.arn
}

output "github_oidc_provider_arn" {
  description = "ARN of the GitHub Actions OIDC identity provider."
  value       = aws_iam_openid_connect_provider.github.arn
}

output "terraform_plan_role_arn" {
  description = "Role for terraform plan in GitHub Actions (set as repository variable)."
  value       = aws_iam_role.terraform_plan.arn
}

output "terraform_apply_role_arn" {
  description = "Role for terraform apply in GitHub Actions (set as environment variable)."
  value       = aws_iam_role.terraform_apply.arn
}
