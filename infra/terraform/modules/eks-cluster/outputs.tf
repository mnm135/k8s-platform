output "cluster_name" {
  description = "Name of the cluster."
  value       = module.eks.cluster_name
}

output "cluster_version" {
  description = "Kubernetes version of the control plane."
  value       = module.eks.cluster_version
}

output "node_security_group_id" {
  description = "Security group shared by the nodes."
  value       = module.eks.node_security_group_id
}

output "load_balancer_security_group_id" {
  description = "Frontend security group of the ALB. Created without rules."
  value       = aws_security_group.load_balancer.id
}

output "load_balancer_controller_version" {
  description = "Release of the AWS Load Balancer Controller that the IAM policy is for."
  value       = local.load_balancer_controller_version
}

output "karpenter_queue_name" {
  description = "Queue with the interruption events."
  value       = module.karpenter.queue_name
}

output "karpenter_instance_profile_name" {
  description = "Instance profile of the nodes made by Karpenter."
  value       = module.karpenter.instance_profile_name
}
