module "karpenter" {
  #checkov:skip=CKV_TF_1:Same as module.eks, pinned by exact version.
  source  = "terraform-aws-modules/eks/aws//modules/karpenter"
  version = "21.31.0"

  cluster_name = module.eks.cluster_name

  namespace       = "kube-system"
  service_account = "karpenter"

  iam_role_name                 = "${var.name}-karpenter"
  iam_role_use_name_prefix      = false
  iam_role_source_arn_condition = true

  enable_inline_policy = true

  node_iam_role_name              = "${var.name}-karpenter-node"
  node_iam_role_use_name_prefix   = false
  node_iam_role_attach_cni_policy = false

  # Gets the name of the node role. Karpenter runs with isolatedVPC and would not delete its own.
  create_instance_profile = true

  queue_name = "${var.name}-karpenter"
}
