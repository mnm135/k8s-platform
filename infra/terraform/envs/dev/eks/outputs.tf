output "cluster_name" {
  description = "Name of the cluster."
  value       = module.eks_cluster.cluster_name
}

output "cluster_version" {
  description = "Kubernetes version of the control plane."
  value       = module.eks_cluster.cluster_version
}
