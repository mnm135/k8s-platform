mock_provider "aws" {
  mock_data "aws_partition" {
    defaults = { partition = "aws", dns_suffix = "amazonaws.com" }
  }

  mock_data "aws_region" {
    defaults = { region = "eu-north-1" }
  }

  mock_data "aws_caller_identity" {
    defaults = { account_id = "111122223333", arn = "arn:aws:iam::111122223333:role/test" }
  }

  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }

  mock_data "aws_iam_roles" {
    defaults = { arns = ["arn:aws:iam::111122223333:role/test"] }
  }

  mock_data "aws_subnets" {
    defaults = { ids = ["subnet-0123456789abcdef0", "subnet-0123456789abcdef1"] }
  }

  mock_data "aws_security_group" {
    defaults = { id = "sg-0123456789abcdef0" }
  }

  mock_data "aws_lb" {
    defaults = {
      arn             = "arn:aws:elasticloadbalancing:eu-north-1:111122223333:loadbalancer/app/test/0123456789abcdef"
      internal        = true
      security_groups = ["sg-0123456789abcdef0"]
    }
  }

  mock_data "aws_acm_certificate" {
    defaults = { arn = "arn:aws:acm:us-east-1:111122223333:certificate/test" }
  }

  mock_data "aws_sns_topic" {
    defaults = { arn = "arn:aws:sns:eu-north-1:111122223333:alerts" }
  }
}

variables {
  account_id         = "111122223333"
  alert_email        = "alerts@example.com"
  notification_email = "customer@example.com"

  orders     = yamldecode(file("../../../../gitops/envs/dev/orders/values-eks.yaml"))
  node_class = yamldecode(file("../../../../gitops/platform/karpenter/eks-dev/ec2nodeclass.yaml")).spec
  karpenter  = yamldecode(file("../../../../gitops/apps/eks-dev/karpenter.yaml")).spec.sources[0]
  controller = yamldecode(file("../../../../gitops/apps/eks-dev/aws-load-balancer-controller.yaml")).spec.sources[0]
  alb        = yamldecode(file("../../../../gitops/platform/alb-gateway/eks-dev/loadbalancerconfiguration.yaml")).spec
  orders_app = yamldecode(file("../../../../gitops/apps/eks-dev/orders.yaml")).spec.template.spec
  listener   = yamldecode(file("../../../../gitops/platform/alb-gateway/eks-dev/gateway.yaml")).spec.listeners[0]
}

run "base" {
  command = plan

  module {
    source = "./base"
  }

  assert {
    condition     = var.orders.route.hostname == local.hostname
    error_message = "The certificates must be for the hostname in gitops/envs/dev/orders/values-eks.yaml."
  }
}

run "network" {
  command = plan

  module {
    source = "./network"
  }

  assert {
    condition     = tolist(var.orders.networkPolicy.database.cidrs) == module.network.isolated_subnet_cidrs
    error_message = "The database ranges in gitops/envs/dev/orders/values-eks.yaml must be the isolated subnets."
  }

  assert {
    condition     = tolist(var.orders.networkPolicy.gateway.cidrs) == module.network.load_balancer_subnet_cidrs
    error_message = "The gateway ranges in gitops/envs/dev/orders/values-eks.yaml must be the load balancer subnets."
  }

  assert {
    condition     = var.node_class.subnetSelectorTerms[0].tags["karpenter.sh/discovery"] == local.name
    error_message = "gitops/platform/karpenter/eks-dev/ec2nodeclass.yaml must select the subnets by the tag they have."
  }

  assert {
    condition     = var.controller.helm.valuesObject.vpcTags.Name == local.name
    error_message = "gitops/apps/eks-dev/aws-load-balancer-controller.yaml must find the VPC by its name."
  }
}

run "eks" {
  command = plan

  module {
    source = "./eks"
  }

  assert {
    condition     = var.karpenter.helm.valuesObject.settings.clusterName == module.eks_cluster.cluster_name
    error_message = "clusterName in gitops/apps/eks-dev/karpenter.yaml must be the cluster."
  }

  assert {
    condition     = var.karpenter.helm.valuesObject.settings.interruptionQueue == module.eks_cluster.karpenter_queue_name
    error_message = "interruptionQueue in gitops/apps/eks-dev/karpenter.yaml must be the queue of Karpenter."
  }

  assert {
    condition     = var.node_class.instanceProfile == module.eks_cluster.karpenter_instance_profile_name
    error_message = "gitops/platform/karpenter/eks-dev/ec2nodeclass.yaml must use the instance profile of the Karpenter nodes."
  }

  assert {
    condition     = var.node_class.securityGroupSelectorTerms[0].tags["karpenter.sh/discovery"] == module.eks_cluster.cluster_name
    error_message = "gitops/platform/karpenter/eks-dev/ec2nodeclass.yaml must select the security group by the tag it has."
  }

  assert {
    condition     = var.node_class.amiSelectorTerms[0].alias == "al2023@v${split("-", local.node_ami_release_version)[1]}"
    error_message = "gitops/platform/karpenter/eks-dev/ec2nodeclass.yaml and the system nodes must use the same AMI release."
  }

  assert {
    condition     = var.controller.targetRevision == module.eks_cluster.load_balancer_controller_version
    error_message = "The chart in gitops/apps/eks-dev/aws-load-balancer-controller.yaml must be the release that the IAM policy is for."
  }

  assert {
    condition     = var.controller.helm.valuesObject.clusterName == module.eks_cluster.cluster_name
    error_message = "clusterName in gitops/apps/eks-dev/aws-load-balancer-controller.yaml must be the cluster."
  }

  assert {
    condition     = var.alb.securityGroups[0] == "${local.name}-alb"
    error_message = "gitops/platform/alb-gateway/eks-dev/loadbalancerconfiguration.yaml must use the security group of the ALB."
  }
}

run "services" {
  command = plan

  module {
    source = "./services"
  }

  assert {
    condition     = var.karpenter.helm.valuesObject.settings.clusterName == local.name
    error_message = "The Pod Identity associations must be in the cluster that gitops uses."
  }

  assert {
    condition     = var.orders.queue.sqs.name == module.orders_services.queue_name
    error_message = "gitops/envs/dev/orders/values-eks.yaml must name the queue."
  }

  assert {
    condition     = var.orders.events.bus == module.orders_services.event_bus_name
    error_message = "gitops/envs/dev/orders/values-eks.yaml must name the event bus."
  }

  assert {
    condition     = var.orders.externalDatabase.secrets == module.orders_services.database_secret_names
    error_message = "gitops/envs/dev/orders/values-eks.yaml must name the secrets of the database users."
  }

  assert {
    condition     = replace(var.orders_app.destination.namespace, "{{ .metadata.labels.env }}", "dev") == local.namespace
    error_message = "The Pod Identity associations must be in the namespace of gitops/apps/eks-dev/orders.yaml."
  }

  assert {
    condition     = var.listener.allowedRoutes.namespaces.selector.matchExpressions[0].values[0] == local.namespace
    error_message = "gitops/platform/alb-gateway/eks-dev/gateway.yaml must allow routes from the namespace of the application."
  }

  assert {
    condition     = var.orders.route.hostname == "orders.${split("@", local.sender)[1]}"
    error_message = "The sender must be in the domain of the environment, which SES verifies."
  }
}

run "edge" {
  command = plan

  module {
    source = "./edge"
  }

  assert {
    condition     = var.orders.route.hostname == local.hostname
    error_message = "The hostname in gitops/envs/dev/orders/values-eks.yaml must be the one CloudFront serves."
  }

  assert {
    condition     = var.listener.hostname == local.hostname
    error_message = "The hostname in gitops/platform/alb-gateway/eks-dev/gateway.yaml must be the one CloudFront serves."
  }

  assert {
    condition     = var.alb.loadBalancerName == data.aws_lb.gateway.name
    error_message = "gitops/platform/alb-gateway/eks-dev/loadbalancerconfiguration.yaml must create the load balancer that CloudFront looks up."
  }

  assert {
    condition     = var.alb.securityGroups[0] == data.aws_security_group.load_balancer.name
    error_message = "gitops/platform/alb-gateway/eks-dev/loadbalancerconfiguration.yaml must use the security group that CloudFront looks up."
  }
}
