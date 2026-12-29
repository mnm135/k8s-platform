locals {
  name = "k8s-platform-dev"

  node_ami_release_version = "1.36.8-20261220"
}

data "aws_vpc" "this" {
  tags = { Name = local.name }
}

data "aws_subnets" "private" {
  filter {
    name   = "vpc-id"
    values = [data.aws_vpc.this.id]
  }

  tags = { tier = "private" }
}

data "aws_iam_roles" "sso" {
  for_each = toset(["PlatformAdministrator", "PlatformReadOnly"])

  name_regex  = "^AWSReservedSSO_${each.key}_[0-9a-f]+$"
  path_prefix = "/aws-reserved/sso.amazonaws.com/"
}

module "eks_cluster" {
  source = "../../../modules/eks-cluster"

  name = local.name

  kubernetes_version       = "1.36"
  node_ami_release_version = local.node_ami_release_version
  addon_versions = {
    aws_ebs_csi_driver     = "v1.70.0-eksbuild.1"
    coredns                = "v1.14.7-eksbuild.42"
    eks_pod_identity_agent = "v1.4.1-eksbuild.3"
    kube_proxy             = "v1.36.0-eksbuild.71"
    metrics_server         = "v0.9.2-eksbuild.1"
    vpc_cni                = "v1.23.3-eksbuild.2"
  }

  vpc_id                  = data.aws_vpc.this.id
  private_subnet_ids      = sort(data.aws_subnets.private.ids)
  api_public_access_cidrs = var.api_public_access_cidrs

  admin_role_arn  = one(data.aws_iam_roles.sso["PlatformAdministrator"].arns)
  viewer_role_arn = one(data.aws_iam_roles.sso["PlatformReadOnly"].arns)
}
