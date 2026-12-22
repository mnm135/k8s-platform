output "vpc_id" {
  description = "ID of the VPC."
  value       = module.network.vpc_id
}

output "nat_public_ips" {
  description = "Public addresses of the NAT gateways."
  value       = module.network.nat_public_ips
}

output "flow_logs_bucket" {
  description = "Bucket with the VPC Flow Logs."
  value       = module.network.flow_logs_bucket
}
