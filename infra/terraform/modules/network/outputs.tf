output "vpc_id" {
  description = "ID of the VPC."
  value       = module.vpc.vpc_id
}

output "private_subnet_cidrs" {
  description = "Ranges of the private subnets (nodes, pods)."
  value       = module.vpc.private_subnets_cidr_blocks
}

output "public_subnet_cidrs" {
  description = "Ranges of the public subnets (NAT gateways)."
  value       = module.vpc.public_subnets_cidr_blocks
}

output "isolated_subnet_cidrs" {
  description = "Ranges of the isolated subnets (RDS)."
  value       = module.vpc.intra_subnets_cidr_blocks
}

output "load_balancer_subnet_cidrs" {
  description = "Ranges of the subnets of the internal ALB."
  value       = tolist(aws_subnet.load_balancer[*].cidr_block)
}

output "nat_public_ips" {
  description = "Public addresses of the NAT gateways: the source of all outbound internet traffic."
  value       = module.vpc.nat_public_ips
}

output "flow_logs_bucket" {
  description = "Bucket with the VPC Flow Logs."
  value       = aws_s3_bucket.flow_logs.bucket
}
