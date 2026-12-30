output "database_host" {
  description = "Address of the database, without the port."
  value       = module.orders_services.database_host
}

output "database_master_secret_name" {
  description = "Secret of the master user, made and rotated by RDS."
  value       = module.orders_services.database_master_secret_name
}
