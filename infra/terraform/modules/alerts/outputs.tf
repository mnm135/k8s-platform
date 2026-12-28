output "topic_name" {
  description = "Name of the topic. Stacks with alarms look it up by this name."
  value       = aws_sns_topic.this.name
}
