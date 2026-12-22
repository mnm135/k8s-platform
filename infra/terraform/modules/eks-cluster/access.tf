locals {
  access_levels = {
    admin  = { principal_arn = var.admin_role_arn, policy = "AmazonEKSClusterAdminPolicy" }
    viewer = { principal_arn = var.viewer_role_arn, policy = "AmazonEKSViewPolicy" }
  }

  access_entries = {
    for level, access in local.access_levels : level => {
      principal_arn = access.principal_arn
      policy_associations = {
        (level) = {
          policy_arn   = "arn:${data.aws_partition.current.partition}:eks::aws:cluster-access-policy/${access.policy}"
          access_scope = { type = "cluster" }
        }
      }
    }
  }
}
