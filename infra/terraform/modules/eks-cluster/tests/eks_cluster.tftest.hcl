mock_provider "aws" {
  mock_data "aws_partition" {
    defaults = { partition = "aws", dns_suffix = "amazonaws.com" }
  }

  mock_data "aws_caller_identity" {
    defaults = { account_id = "111122223333", arn = "arn:aws:iam::111122223333:role/test" }
  }

  mock_data "aws_default_tags" {
    defaults = {
      tags = { project = "test", env = "test", stack = "envs/test/eks", managed-by = "terraform" }
    }
  }

  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }

  mock_resource "aws_iam_role" {
    defaults = { arn = "arn:aws:iam::111122223333:role/mock" }
  }

  mock_resource "aws_iam_policy" {
    defaults = { arn = "arn:aws:iam::111122223333:policy/mock" }
  }

  mock_resource "aws_eks_cluster" {
    defaults = {
      certificate_authority     = [{ data = "bW9jaw==" }]
      kubernetes_network_config = { service_ipv4_cidr = "172.20.0.0/16" }
      vpc_config                = { cluster_security_group_id = "sg-0123456789abcdef0" }
    }
  }

  mock_resource "aws_sqs_queue" {
    defaults = {
      arn = "arn:aws:sqs:eu-north-1:111122223333:mock"
      url = "https://sqs.eu-north-1.amazonaws.com/111122223333/mock"
    }
  }

  mock_resource "aws_launch_template" {
    defaults = { id = "lt-0123456789abcdef0" }
  }
}

mock_provider "time" {}

variables {
  name                     = "k8s-platform-test"
  kubernetes_version       = "1.36"
  node_ami_release_version = "1.36.8-20261220"
  addon_versions = {
    aws_ebs_csi_driver     = "v1.0.0-eksbuild.1"
    coredns                = "v1.0.0-eksbuild.1"
    eks_pod_identity_agent = "v1.0.0-eksbuild.1"
    kube_proxy             = "v1.0.0-eksbuild.1"
    metrics_server         = "v1.0.0-eksbuild.1"
    vpc_cni                = "v1.0.0-eksbuild.1"
  }
  vpc_id             = "vpc-0123456789abcdef0"
  private_subnet_ids = ["subnet-0123456789abcdef0", "subnet-0123456789abcdef1"]
  admin_role_arn     = "arn:aws:iam::111122223333:role/admin"
  viewer_role_arn    = "arn:aws:iam::111122223333:role/viewer"
}

run "creates_the_cluster" {
  variables {
    api_public_access_cidrs = ["203.0.113.10/32"]
  }

  assert {
    condition     = output.cluster_version == "1.36"
    error_message = "The control plane must run the requested version."
  }

  assert {
    condition     = toset(keys(aws_iam_role.addon)) == toset(["vpc-cni", "aws-ebs-csi-driver"])
    error_message = "Only the add-ons that call AWS APIs get a role."
  }
}

run "tags_what_terraform_does_not_create" {
  command = plan

  assert {
    condition = (
      local.node_tags["Name"] == "k8s-platform-test-system" &&
      local.node_tags["project"] == "test" &&
      local.node_tags["env"] == "test"
    )
    error_message = "Nodes need a name with the cluster in it and the cost allocation tags."
  }

  assert {
    condition = jsondecode(local.addons["aws-ebs-csi-driver"].configuration_values).controller.extraVolumeTags == {
      project = "test"
      env     = "test"
    }
    error_message = "Volumes of claims need the cost allocation tags, without managed-by and stack."
  }
}

run "derives_the_karpenter_names_from_the_cluster_name" {
  assert {
    condition = (
      module.karpenter.iam_role_name == "k8s-platform-test-karpenter" &&
      module.karpenter.instance_profile_name == "k8s-platform-test-karpenter-node" &&
      module.karpenter.queue_name == "k8s-platform-test-karpenter"
    )
    error_message = "gitops refers to the queue and the instance profile by these names."
  }

  assert {
    condition     = module.karpenter.namespace == "kube-system" && module.karpenter.service_account == "karpenter"
    error_message = "The Pod Identity association must match the ServiceAccount of the chart."
  }
}

run "keeps_the_load_balancer_internal" {
  assert {
    condition = jsondecode(aws_iam_role_policy.deny_public_load_balancers.policy).Statement == [{
      Sid       = "DenyPublicLoadBalancers"
      Effect    = "Deny"
      Action    = "elasticloadbalancing:CreateLoadBalancer"
      Resource  = "*"
      Condition = { StringNotEquals = { "elasticloadbalancing:Scheme" = "internal" } }
    }]
    error_message = "The controller may only create internal load balancers, also when the scheme is missing."
  }

  assert {
    condition     = aws_iam_role_policy.deny_public_load_balancers.role == aws_iam_role_policy.load_balancer_controller.role
    error_message = "The Deny must be on the role of the controller."
  }

  assert {
    condition = (
      aws_eks_pod_identity_association.load_balancer_controller.namespace == "kube-system" &&
      aws_eks_pod_identity_association.load_balancer_controller.service_account == "aws-load-balancer-controller"
    )
    error_message = "The Pod Identity association must match the ServiceAccount of the chart."
  }

  assert {
    condition     = aws_security_group.load_balancer.tags["Name"] == "k8s-platform-test-alb"
    error_message = "gitops refers to the security group by its Name tag."
  }
}

run "plans_without_public_access" {
  command = plan
}

run "rejects_an_api_open_to_the_internet" {
  command = plan

  variables {
    api_public_access_cidrs = ["0.0.0.0/0"]
  }

  expect_failures = [var.api_public_access_cidrs]
}

run "rejects_a_zero_mask_written_as_00" {
  command = plan

  variables {
    api_public_access_cidrs = ["0.0.0.0/00"]
  }

  expect_failures = [var.api_public_access_cidrs]
}

run "rejects_the_internet_in_two_halves" {
  command = plan

  variables {
    api_public_access_cidrs = ["0.0.0.0/1", "128.0.0.0/1"]
  }

  expect_failures = [var.api_public_access_cidrs]
}

run "rejects_an_ami_of_another_version" {
  command = plan

  variables {
    node_ami_release_version = "1.35.8-20261220"
  }

  expect_failures = [var.node_ami_release_version]
}

run "rejects_a_single_subnet" {
  command = plan

  variables {
    private_subnet_ids = ["subnet-0123456789abcdef0"]
  }

  expect_failures = [var.private_subnet_ids]
}
