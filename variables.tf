variable "aws_region" {
  description = "AWS region"
  type        = string
  default     = "eu-west-1"
}

variable "project_name" {
  description = "Prefix for every resource name"
  type        = string
  default     = "medlink"
}

variable "vpc_cidr" {
  description = "VPC CIDR block"
  type        = string
  default     = "10.0.0.0/16"
}

# ---------------------------------------------------------------- cost switch

variable "cluster_enabled" {
  description = <<-EOT
    true  = EKS cluster, nodes and the Vault EC2 instance are running.
    false = "pause": they are destroyed, but the VPC, the Vault data volume,
            the KMS key, the S3 bucket and the Sealed Secrets key are kept,
            so the next "true" brings everything back with the same data.
  EOT
  type        = bool
  default     = true
}

variable "enable_nat_gateway" {
  description = "NAT gateway for the private subnets (~$35/month). Nothing needs it: nodes and Vault run in public subnets."
  type        = bool
  default     = false
}

variable "allowed_cidrs" {
  description = "CIDRs allowed to reach the EKS API and the Traefik NodePorts. Set it to your own IP (x.x.x.x/32)."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

# ---------------------------------------------------------------- EKS

variable "kubernetes_version" {
  description = "EKS version. Keep it in standard support ($0.10/h), extended support costs $0.60/h."
  type        = string
  default     = "1.36"
}

variable "node_capacity_type" {
  description = "SPOT (~60-70% cheaper, can be interrupted) or ON_DEMAND"
  type        = string
  default     = "SPOT"

  validation {
    condition     = contains(["SPOT", "ON_DEMAND"], var.node_capacity_type)
    error_message = "node_capacity_type must be SPOT or ON_DEMAND."
  }
}

variable "node_instance_types" {
  description = "Instance types for the node group. Several 8 GiB types make Spot capacity easier to find."
  type        = list(string)
  default     = ["t3.large", "t3a.large", "m5.large", "m5a.large"]
}

variable "node_desired_size" {
  type    = number
  default = 2
}

variable "node_min_size" {
  type    = number
  default = 1
}

variable "node_max_size" {
  type    = number
  default = 3
}

variable "node_disk_size" {
  description = "Root volume size (GiB) of each node"
  type        = number
  default     = 30
}

# ---------------------------------------------------------------- Vault

variable "vault_instance_type" {
  type    = string
  default = "t3.micro"
}

variable "vault_private_ip" {
  description = "Fixed private IP of the Vault instance, in the first public subnet. The GitOps repo points the vault-active Service at it."
  type        = string
  default     = "10.0.0.10"
}

variable "vault_data_volume_size" {
  description = "Size (GiB) of the EBS volume holding Vault's Raft data"
  type        = number
  default     = 5
}

# ---------------------------------------------------------------- budget

variable "budget_email" {
  description = "Email for AWS Budgets alerts. Empty = no budget."
  type        = string
  default     = ""
}

variable "budget_limit_usd" {
  description = "Monthly budget (USD) for the alerts"
  type        = number
  default     = 30
}
