output "database_host" {
  description = "Address of the database, without the port."
  value       = module.orders_services.database_host
}

output "database_master_secret_name" {
  description = "Secret of the master user, made and rotated by RDS."
  value       = module.orders_services.database_master_secret_name
}

output "queue_name" {
  description = "Name of the queue."
  value       = module.orders_services.queue_name
}

output "dead_letter_queue_name" {
  description = "Name of the dead-letter queue."
  value       = module.orders_services.dead_letter_queue_name
}
