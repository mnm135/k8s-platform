output "url" {
  description = "Public address of the application."
  value       = "https://${var.hostname}"
}

output "frontend_bucket" {
  description = "Bucket for the static frontend."
  value       = aws_s3_bucket.frontend.bucket
}
