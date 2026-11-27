module "vpc" {
  source             = "./modules/vpc"
  project_name       = var.project_name
  vpc_cidr           = var.vpc_cidr
  enable_nat_gateway = var.enable_nat_gateway
}

module "iam" {
  source       = "./modules/iam"
  project_name = var.project_name
}

module "s3" {
  source       = "./modules/s3"
  project_name = var.project_name
}

module "eks" {
  source = "./modules/eks"
  count  = var.cluster_enabled ? 1 : 0

  project_name         = var.project_name
  kubernetes_version   = var.kubernetes_version
  eks_cluster_role_arn = module.iam.eks_cluster_role_arn
  eks_nodes_role_arn   = module.iam.eks_nodes_role_arn
  eks_cluster_sg_id    = module.vpc.eks_cluster_sg_id
  public_subnet_ids    = module.vpc.public_subnet_ids
  private_subnet_ids   = module.vpc.private_subnet_ids
  allowed_cidrs        = var.allowed_cidrs
  node_capacity_type   = var.node_capacity_type
  node_instance_types  = var.node_instance_types
  node_desired_size    = var.node_desired_size
  node_min_size        = var.node_min_size
  node_max_size        = var.node_max_size
  node_disk_size       = var.node_disk_size

  # The IAM role policies must exist before the cluster/nodes, and must be
  # deleted after them.
  depends_on = [module.iam]
}

module "vault" {
  source = "./modules/vault"

  project_name         = var.project_name
  aws_region           = var.aws_region
  vpc_id               = module.vpc.vpc_id
  vpc_cidr             = var.vpc_cidr
  subnet_id            = module.vpc.public_subnet_ids[0]
  availability_zone    = module.vpc.public_subnet_azs[0]
  private_ip           = var.vault_private_ip
  instance_type        = var.vault_instance_type
  instance_enabled     = var.cluster_enabled
  data_volume_size     = var.vault_data_volume_size
  snapshot_bucket_name = module.s3.bucket_name
  snapshot_bucket_arn  = module.s3.bucket_arn
}

# ---------------------------------------------------------------- Sealed Secrets key
# Generated once and kept across cluster re-creations: scripts/cluster-up.sh
# installs it before the controller starts, so the SealedSecrets committed in
# the GitOps repo stay valid after a pause/resume.

resource "tls_private_key" "sealed_secrets" {
  algorithm = "RSA"
  rsa_bits  = 4096
}

resource "tls_self_signed_cert" "sealed_secrets" {
  private_key_pem       = tls_private_key.sealed_secrets.private_key_pem
  validity_period_hours = 87600 # 10 years

  subject {
    common_name  = "sealed-secret"
    organization = "sealed-secret"
  }

  allowed_uses = ["key_encipherment", "digital_signature", "data_encipherment"]
}

resource "local_file" "sealed_secrets_cert" {
  filename        = "${path.root}/generated/sealed-secrets-cert.pem"
  content         = tls_self_signed_cert.sealed_secrets.cert_pem
  file_permission = "0644"
}

# ---------------------------------------------------------------- budget alerts

resource "aws_budgets_budget" "monthly" {
  count = var.budget_email == "" ? 0 : 1

  name         = "${var.project_name}-monthly"
  budget_type  = "COST"
  limit_amount = tostring(var.budget_limit_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  dynamic "notification" {
    for_each = [50, 80, 100]
    content {
      comparison_operator        = "GREATER_THAN"
      threshold                  = notification.value
      threshold_type             = "PERCENTAGE"
      notification_type          = "ACTUAL"
      subscriber_email_addresses = [var.budget_email]
    }
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "FORECASTED"
    subscriber_email_addresses = [var.budget_email]
  }
}

# Vault Kubernetes auth: Vault checks pod tokens by calling the EKS API
# (TokenReview) through the cluster's private endpoint.
resource "aws_vpc_security_group_ingress_rule" "vault_to_eks_api" {
  security_group_id            = module.vpc.eks_cluster_sg_id
  referenced_security_group_id = module.vault.security_group_id
  from_port                    = 443
  to_port                      = 443
  ip_protocol                  = "tcp"
  description                  = "Vault Kubernetes auth (TokenReview) to the EKS API"
}
