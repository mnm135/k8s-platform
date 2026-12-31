output "isolated_subnet_cidrs" {
  description = "Ranges of the isolated subnets (RDS)."
  value       = module.vpc.intra_subnets_cidr_blocks
}

output "load_balancer_subnet_cidrs" {
  description = "Ranges of the subnets of the internal ALB."
  value       = tolist(aws_subnet.load_balancer[*].cidr_block)
}
