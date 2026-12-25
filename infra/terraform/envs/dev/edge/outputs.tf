output "url" {
  description = "Public address of the application."
  value       = module.edge.url
}

output "distribution_id" {
  description = "ID of the CloudFront distribution, for cache invalidations."
  value       = module.edge.distribution_id
}

output "frontend_bucket" {
  description = "Bucket for the static frontend."
  value       = module.edge.frontend_bucket
}
