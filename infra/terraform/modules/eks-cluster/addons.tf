data "aws_partition" "current" {}

data "aws_caller_identity" "current" {}

locals {
  addons = {
    eks-pod-identity-agent = {
      addon_version  = var.addon_versions.eks_pod_identity_agent
      before_compute = true
    }
    vpc-cni = {
      addon_version  = var.addon_versions.vpc_cni
      before_compute = true
      configuration_values = jsonencode({
        enableNetworkPolicy = "true"
        env = {
          ENABLE_PREFIX_DELEGATION = "true"
          WARM_PREFIX_TARGET       = "1"
        }
      })
      pod_identity_association = [{
        role_arn        = aws_iam_role.addon["vpc-cni"].arn
        service_account = local.addon_roles["vpc-cni"].service_account
      }]
    }
    kube-proxy = {
      addon_version = var.addon_versions.kube_proxy
    }
    coredns = {
      addon_version = var.addon_versions.coredns
    }
    aws-ebs-csi-driver = {
      addon_version = var.addon_versions.aws_ebs_csi_driver
      configuration_values = jsonencode({
        controller = { extraVolumeTags = local.volume_tags }
      })
      pod_identity_association = [{
        role_arn        = aws_iam_role.addon["aws-ebs-csi-driver"].arn
        service_account = local.addon_roles["aws-ebs-csi-driver"].service_account
      }]
    }
    metrics-server = {
      addon_version = var.addon_versions.metrics_server
    }
  }

  addon_roles = {
    vpc-cni = {
      service_account = "aws-node"
      policy          = "AmazonEKS_CNI_Policy"
    }
    aws-ebs-csi-driver = {
      service_account = "ebs-csi-controller-sa"
      policy          = "AmazonEBSCSIDriverPolicyV2"
    }
  }
}

data "aws_iam_policy_document" "pod_identity" {
  statement {
    actions = ["sts:AssumeRole", "sts:TagSession"]

    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_iam_role" "addon" {
  for_each = local.addon_roles

  name               = "${var.name}-${each.key}"
  description        = "EKS add-on ${each.key} of ${var.name}, assumed through Pod Identity."
  assume_role_policy = data.aws_iam_policy_document.pod_identity.json
}

resource "aws_iam_role_policy_attachment" "addon" {
  for_each = local.addon_roles

  role       = aws_iam_role.addon[each.key].name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/${each.value.policy}"
}
