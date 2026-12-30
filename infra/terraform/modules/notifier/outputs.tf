output "ready_event_target_id" {
  description = "Known when events reach the queue: the rule, its target and the queue policies are there."
  value       = aws_cloudwatch_event_target.queue.id
}
