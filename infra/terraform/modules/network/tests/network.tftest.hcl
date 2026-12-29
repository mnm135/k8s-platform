mock_provider "aws" {
  mock_data "aws_region" {
    defaults = { region = "eu-north-1" }
  }

  mock_data "aws_partition" {
    defaults = { partition = "aws" }
  }

  mock_data "aws_caller_identity" {
    defaults = { account_id = "111122223333" }
  }

  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }

  mock_resource "aws_s3_bucket" {
    defaults = { arn = "arn:aws:s3:::example-flow-logs" }
  }
}

variables {
  name                  = "k8s-platform-test"
  cluster_name          = "k8s-platform-test"
  vpc_cidr              = "10.10.0.0/16"
  azs                   = ["eu-north-1a", "eu-north-1b"]
  nat_gateway_per_az    = false
  flow_logs_bucket_name = "example-flow-logs"
}

run "one_shared_nat_gateway" {
  assert {
    condition     = length(output.nat_public_ips) == 1
    error_message = "nat_gateway_per_az = false must create one NAT gateway."
  }

  assert {
    condition     = output.private_subnet_cidrs == tolist(["10.10.0.0/19", "10.10.32.0/19"])
    error_message = "Unexpected private subnet ranges."
  }

  assert {
    condition     = output.public_subnet_cidrs == tolist(["10.10.96.0/24", "10.10.97.0/24"])
    error_message = "Unexpected public subnet ranges."
  }

  assert {
    condition     = output.isolated_subnet_cidrs == tolist(["10.10.100.0/24", "10.10.101.0/24"])
    error_message = "Unexpected isolated subnet ranges."
  }

  assert {
    condition     = output.load_balancer_subnet_cidrs == tolist(["10.10.104.0/24", "10.10.105.0/24"])
    error_message = "Unexpected load balancer subnet ranges."
  }
}

run "keeps_the_load_balancer_apart_from_the_pods" {
  assert {
    condition = alltrue([
      for subnet in aws_subnet.load_balancer :
      subnet.tags["kubernetes.io/role/internal-elb"] == "1" &&
      subnet.tags["tier"] != "private" &&
      !contains(keys(subnet.tags), "karpenter.sh/discovery")
    ])
    error_message = "The controller has to find these subnets; Karpenter and the EKS stack (tier = private) must not."
  }

  assert {
    condition = alltrue([
      for tags in module.vpc.private_subnet_objects[*].tags : !contains(keys(tags), "kubernetes.io/role/internal-elb")
    ])
    error_message = "The ALB must not be placed in the subnets of the nodes and pods."
  }

  assert {
    condition     = length(aws_route_table_association.load_balancer) == length(var.azs)
    error_message = "Every load balancer subnet needs the route table without a way out of the VPC."
  }
}

run "nat_gateway_per_zone" {
  variables {
    nat_gateway_per_az = true
  }

  assert {
    condition     = length(output.nat_public_ips) == 2
    error_message = "nat_gateway_per_az = true must create one NAT gateway per zone."
  }
}

run "rejects_a_single_zone" {
  command = plan

  variables {
    azs = ["eu-north-1a"]
  }

  expect_failures = [var.azs]
}

run "rejects_a_range_other_than_16" {
  command = plan

  variables {
    vpc_cidr = "10.10.0.0/20"
  }

  expect_failures = [var.vpc_cidr]
}
