output "zone_name_servers" {
  description = "Name servers of dev.emazik.dev, for delegated_zones in the foundation stack."
  value       = module.dns.name_servers
}
