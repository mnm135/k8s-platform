output "url" {
  description = "Public address of the application."
  value       = "https://${var.hostname}"
}

output "distribution_id" {
  description = "ID of the CloudFront distribution, for cache invalidations."
  value       = aws_cloudfront_distribution.this.id
}

output "frontend_bucket" {
  description = "Bucket for the static frontend."
  value       = aws_s3_bucket.frontend.bucket
}
