output "database_host" {
  description = "Address of the database, without the port."
  value       = aws_db_instance.this.address
}

output "database_master_secret_name" {
  description = "Secret of the master user, made and rotated by RDS."
  value       = regex("^arn:[^:]+:secretsmanager:[^:]+:[0-9]+:secret:(.+)-[A-Za-z0-9]{6}$", local.master_secret_arn)[0]
}

output "queue_name" {
  description = "Name of the queue."
  value       = aws_sqs_queue.orders.name
}

output "dead_letter_queue_name" {
  description = "Name of the dead-letter queue."
  value       = aws_sqs_queue.dead_letter.name
}

output "event_bus_name" {
  description = "Name of the event bus."
  value       = aws_cloudwatch_event_bus.orders.name
}

output "database_secret_names" {
  description = "Secrets of the database users, by user."
  value       = { for user, secret in aws_secretsmanager_secret.database : user => secret.name }
}
