output "function_name" {
  description = "Name of the Lambda function."
  value       = aws_lambda_function.this.function_name
}

output "queue_name" {
  description = "Name of the queue with the events."
  value       = aws_sqs_queue.this.name
}

output "dead_letter_queue_name" {
  description = "Name of the dead-letter queue."
  value       = aws_sqs_queue.dead_letter.name
}

output "ready_event_target_id" {
  description = "Known when events reach the queue: the rule, its target and the queue policies are there."
  value       = aws_cloudwatch_event_target.queue.id
}
