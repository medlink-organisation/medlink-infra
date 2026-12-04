output "vpc_id" {
  value = module.vpc.vpc_id
}

output "cluster_name" {
  description = "Empty while paused"
  value       = try(module.eks[0].cluster_name, "")
}

output "cluster_endpoint" {
  value = try(module.eks[0].cluster_endpoint, "")
}

output "kubeconfig_command" {
  value = try("aws eks update-kubeconfig --region ${var.aws_region} --name ${module.eks[0].cluster_name}", "cluster paused")
}

output "vault_private_ip" {
  description = "Goes into values/prod/vault-bootstrap.yaml (externalVault.ip) in the GitOps repo"
  value       = module.vault.private_ip
}

output "vault_instance_id" {
  description = "Connect with: aws ssm start-session --target <id>"
  value       = module.vault.instance_id
}

output "vault_ssm_prefix" {
  description = "SSM prefix containing legacy recovery material and the dedicated snapshot token; applications use Kubernetes auth"
  value       = module.vault.ssm_prefix
}

output "snapshot_bucket" {
  description = "Daily Vault Raft snapshots"
  value       = module.s3.bucket_name
}

output "sealed_secrets_cert_file" {
  description = "Public cert for kubeseal --cert (stable across cluster re-creations)"
  value       = local_file.sealed_secrets_cert.filename
}

output "sealed_secrets_private_key" {
  description = "Installed in the cluster by scripts/cluster-up.sh"
  value       = tls_private_key.sealed_secrets.private_key_pem
  sensitive   = true
}

output "sealed_secrets_cert" {
  value = tls_self_signed_cert.sealed_secrets.cert_pem
}
