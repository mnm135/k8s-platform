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

output "event_bus_name" {
  description = "Name of the event bus."
  value       = module.orders_services.event_bus_name
}

output "notifier_function_name" {
  description = "Name of the Lambda function that sends the e-mails."
  value       = module.notifier.function_name
}

output "notifier_dead_letter_queue_name" {
  description = "Name of the dead-letter queue of the notifier."
  value       = module.notifier.dead_letter_queue_name
}
