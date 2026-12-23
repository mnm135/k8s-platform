module "eks" {
  #checkov:skip=CKV_TF_1:Registry modules are pinned by exact version; a commit hash needs a git source, which Renovate and the registry docs do not cover as well.
  source  = "terraform-aws-modules/eks/aws"
  version = "21.30.2"

  name               = var.name
  kubernetes_version = var.kubernetes_version

  upgrade_policy = { support_type = "STANDARD" }

  vpc_id     = var.vpc_id
  subnet_ids = var.private_subnet_ids

  endpoint_private_access      = true
  endpoint_public_access       = length(var.api_public_access_cidrs) > 0
  endpoint_public_access_cidrs = length(var.api_public_access_cidrs) > 0 ? var.api_public_access_cidrs : null

  authentication_mode                      = "API"
  enable_cluster_creator_admin_permissions = false
  access_entries                           = local.access_entries

  enable_irsa = false

  create_kms_key    = false
  encryption_config = null

  enabled_log_types                      = ["audit", "authenticator"]
  cloudwatch_log_group_retention_in_days = var.log_retention_days

  addons = local.addons

  node_security_group_tags = { "karpenter.sh/discovery" = var.name }

  eks_managed_node_groups = {
    system = {
      ami_type                       = "AL2023_ARM_64_STANDARD"
      ami_release_version            = var.node_ami_release_version
      use_latest_ami_release_version = false

      capacity_type  = "ON_DEMAND"
      instance_types = [var.system_node_instance_type]
      min_size       = length(var.private_subnet_ids)
      desired_size   = length(var.private_subnet_ids)
      max_size       = length(var.private_subnet_ids) + 1

      iam_role_attach_cni_policy = false

      launch_template_tags = local.node_tags

      taints = {
        platform = {
          key    = "CriticalAddonsOnly"
          value  = "true"
          effect = "NO_SCHEDULE"
        }
      }

      metadata_options = {
        http_endpoint               = "enabled"
        http_tokens                 = "required"
        http_put_response_hop_limit = 1
      }

      block_device_mappings = {
        root = {
          device_name = "/dev/xvda"
          ebs = {
            volume_type           = "gp3"
            volume_size           = 20
            encrypted             = true
            delete_on_termination = true
          }
        }
      }
    }
  }
}
