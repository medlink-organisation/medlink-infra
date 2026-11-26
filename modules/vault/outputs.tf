output "private_ip" {
  value = var.private_ip
}

output "instance_id" {
  value = try(aws_instance.vault[0].id, "")
}

output "kms_key_id" {
  value = aws_kms_key.vault_unseal.key_id
}

output "ssm_prefix" {
  value = local.ssm_prefix
}

output "security_group_id" {
  value = aws_security_group.vault.id
}
