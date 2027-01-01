# For a /16 VPC: /19 private subnets from the start (at most three, up to x.y.95.255), then /24 subnets
# whose third octet is 96+ for public, 100+ for isolated and 104+ for load balancers.
locals {
  private_subnets  = [for i in range(length(var.azs)) : cidrsubnet(var.vpc_cidr, 3, i)]
  public_subnets   = [for i in range(length(var.azs)) : cidrsubnet(var.vpc_cidr, 8, 96 + i)]
  isolated_subnets = [for i in range(length(var.azs)) : cidrsubnet(var.vpc_cidr, 8, 100 + i)]

  load_balancer_subnets = [for i in range(length(var.azs)) : cidrsubnet(var.vpc_cidr, 8, 104 + i)]

  postgres_port = 5432
}

module "vpc" {
  #checkov:skip=CKV_TF_1:Registry modules are pinned by exact version; a commit hash needs a git source, which Renovate and the registry docs do not cover as well.
  source  = "terraform-aws-modules/vpc/aws"
  version = "6.9.0"

  name = var.name
  cidr = var.vpc_cidr
  azs  = var.azs

  private_subnets     = local.private_subnets
  public_subnets      = local.public_subnets
  intra_subnets       = local.isolated_subnets
  intra_subnet_suffix = "isolated"

  enable_nat_gateway     = true
  single_nat_gateway     = !var.nat_gateway_per_az
  one_nat_gateway_per_az = var.nat_gateway_per_az

  private_subnet_tags = {
    tier                     = "private"
    "karpenter.sh/discovery" = var.name
  }

  # No kubernetes.io/role/elb tag, because the load balancer is internal (behind
  # CloudFront). This alone does not prevent an internet-facing one: without role tags the
  # controller (2.12.1+) finds public subnets by their route to the Internet Gateway.
  public_subnet_tags = { tier = "public" }
  intra_subnet_tags  = { tier = "isolated" }

  # NACLs are stateless: the reply to a connection on 5432 needs its own outbound rule.
  intra_dedicated_network_acl = true
  intra_inbound_acl_rules = [
    for i, cidr in local.private_subnets : {
      rule_number = 100 + i
      rule_action = "allow"
      protocol    = "tcp"
      from_port   = local.postgres_port
      to_port     = local.postgres_port
      cidr_block  = cidr
    }
  ]
  intra_outbound_acl_rules = [
    for i, cidr in local.private_subnets : {
      rule_number = 100 + i
      rule_action = "allow"
      protocol    = "tcp"
      from_port   = 1024
      to_port     = 65535
      cidr_block  = cidr
    }
  ]

  manage_default_security_group  = true
  default_security_group_ingress = []
  default_security_group_egress  = []
}

resource "aws_subnet" "load_balancer" {
  count = length(var.azs)

  vpc_id            = module.vpc.vpc_id
  availability_zone = var.azs[count.index]
  cidr_block        = local.load_balancer_subnets[count.index]

  tags = {
    Name                              = "${var.name}-load-balancer-${var.azs[count.index]}"
    tier                              = "load-balancer"
    "kubernetes.io/role/internal-elb" = "1"
  }
}

resource "aws_route_table" "load_balancer" {
  vpc_id = module.vpc.vpc_id

  tags = { Name = "${var.name}-load-balancer" }
}

resource "aws_route_table_association" "load_balancer" {
  count = length(var.azs)

  subnet_id      = aws_subnet.load_balancer[count.index].id
  route_table_id = aws_route_table.load_balancer.id
}

data "aws_region" "current" {}

resource "aws_vpc_endpoint" "s3" {
  vpc_id            = module.vpc.vpc_id
  service_name      = "com.amazonaws.${data.aws_region.current.region}.s3"
  vpc_endpoint_type = "Gateway"
  route_table_ids   = module.vpc.private_route_table_ids

  tags = { Name = "${var.name}-s3" }
}
