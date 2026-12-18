output "json" {
  description = "Policy document with the deny statements, to attach as an inline policy of a plan role."
  value       = data.aws_iam_policy_document.this.minified_json
}
