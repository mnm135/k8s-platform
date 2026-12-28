output "repository_urls" {
  description = "Addresses of the repositories, by name."
  value       = { for name, repository in aws_ecr_repository.this : name => repository.repository_url }
}

output "push_role_name" {
  description = "Name of the role GitHub Actions assumes to push images."
  value       = aws_iam_role.push.name
}
