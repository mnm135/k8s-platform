output "zone_name" {
  description = "Name of the hosted zone."
  value       = aws_route53_zone.this.name
}

output "name_servers" {
  description = "Name servers of the zone, for the delegation in the parent zone."
  value       = aws_route53_zone.this.name_servers
}

output "zone_id" {
  description = "ID of the hosted zone."
  value       = aws_route53_zone.this.zone_id
}
