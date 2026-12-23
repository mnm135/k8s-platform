output "repository_name" {
  description = "Name of the ECR repository."
  value       = aws_ecr_repository.this.name
}

output "push_role_name" {
  description = "Name of the role GitHub Actions assumes to push images."
  value       = aws_iam_role.push.name
}
