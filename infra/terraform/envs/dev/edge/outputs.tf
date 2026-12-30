output "url" {
  description = "Public address of the application."
  value       = module.edge.url
}

output "frontend_bucket" {
  description = "Bucket for the static frontend."
  value       = module.edge.frontend_bucket
}
