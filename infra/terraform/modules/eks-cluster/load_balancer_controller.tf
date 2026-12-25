locals {
  # Unchanged docs/install/iam_policy.json of this controller release. make lint compares the
  # version with the chart in gitops.
  load_balancer_controller_version = "3.8.0"
}

resource "aws_iam_role" "load_balancer_controller" {
  name               = "${var.name}-aws-load-balancer-controller"
  description        = "AWS Load Balancer Controller of ${var.name}, assumed through Pod Identity."
  assume_role_policy = data.aws_iam_policy_document.pod_identity.json
}

resource "aws_iam_role_policy" "load_balancer_controller" {
  name   = "controller"
  role   = aws_iam_role.load_balancer_controller.id
  policy = file("${path.module}/policies/aws-load-balancer-controller-v${local.load_balancer_controller_version}.json")
}

resource "aws_iam_role_policy" "deny_public_load_balancers" {
  name = "deny-public-load-balancers"
  role = aws_iam_role.load_balancer_controller.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenyPublicLoadBalancers"
      Effect    = "Deny"
      Action    = "elasticloadbalancing:CreateLoadBalancer"
      Resource  = "*"
      Condition = { StringNotEquals = { "elasticloadbalancing:Scheme" = "internal" } }
    }]
  })
}

resource "aws_eks_pod_identity_association" "load_balancer_controller" {
  cluster_name    = module.eks.cluster_name
  namespace       = "kube-system"
  service_account = "aws-load-balancer-controller"
  role_arn        = aws_iam_role.load_balancer_controller.arn

  depends_on = [aws_iam_role_policy.deny_public_load_balancers]
}

resource "aws_security_group" "load_balancer" {
  #checkov:skip=CKV2_AWS_5:The controller attaches it to the ALB, which Terraform does not know.
  name        = "${var.name}-alb"
  description = "Clients of the internal ALB of ${var.name}"
  vpc_id      = var.vpc_id

  tags = { Name = "${var.name}-alb" }
}
