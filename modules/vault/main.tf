locals {
  name       = "${var.project_name}-vault"
  ssm_prefix = "/${var.project_name}/vault"
}

data "aws_caller_identity" "current" {}

data "aws_ssm_parameter" "al2023_ami" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

# ---------------------------------------------------------------- KMS auto-unseal
# Vault unseals itself with this key on every start: no manual unsealing after
# a reboot or a pause/resume. ~$1/month.
resource "aws_kms_key" "vault_unseal" {
  description             = "${local.name} auto-unseal"
  deletion_window_in_days = 7
  enable_key_rotation     = true

  tags = { Name = "${local.name}-unseal" }
}

resource "aws_kms_alias" "vault_unseal" {
  name          = "alias/${local.name}-unseal"
  target_key_id = aws_kms_key.vault_unseal.key_id
}

# ---------------------------------------------------------------- network

resource "aws_security_group" "vault" {
  name        = "${local.name}-sg"
  description = "Vault API, reachable from inside the VPC only"
  vpc_id      = var.vpc_id

  ingress {
    description = "Vault API from the VPC (EKS pods and nodes)"
    from_port   = 8200
    to_port     = 8200
    protocol    = "tcp"
    cidr_blocks = [var.vpc_cidr]
  }

  egress {
    description = "Packages, KMS, SSM, S3"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "${local.name}-sg" }
}

# ---------------------------------------------------------------- IAM

resource "aws_iam_role" "vault" {
  name = "${local.name}-role"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "vault" {
  name = "${local.name}-policy"
  role = aws_iam_role.vault.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "AutoUnseal"
        Effect   = "Allow"
        Action   = ["kms:Encrypt", "kms:Decrypt", "kms:DescribeKey"]
        Resource = aws_kms_key.vault_unseal.arn
      },
      {
        Sid      = "ReadSnapshotToken"
        Effect   = "Allow"
        Action   = ["ssm:GetParameter"]
        Resource = "arn:aws:ssm:${var.aws_region}:${data.aws_caller_identity.current.account_id}:parameter${local.ssm_prefix}/snapshot-token"
      },
      {
        Sid      = "Snapshots"
        Effect   = "Allow"
        Action   = ["s3:PutObject"]
        Resource = "${var.snapshot_bucket_arn}/vault-snapshots/*"
      }
    ]
  })
}

# Shell access through "aws ssm start-session" (no SSH key, no port 22).
resource "aws_iam_role_policy_attachment" "ssm_core" {
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
  role       = aws_iam_role.vault.name
}

resource "aws_iam_instance_profile" "vault" {
  name = "${local.name}-profile"
  role = aws_iam_role.vault.name
}

# ---------------------------------------------------------------- data volume
# Raft data lives on its own volume, so the instance can be destroyed
# (pause, AMI change) and re-created without losing Vault's content.
resource "aws_ebs_volume" "data" {
  availability_zone = var.availability_zone
  size              = var.data_volume_size
  type              = "gp3"
  encrypted         = true

  tags = { Name = "${local.name}-data" }
}

# ---------------------------------------------------------------- instance

resource "aws_instance" "vault" {
  count = var.instance_enabled ? 1 : 0

  ami                    = data.aws_ssm_parameter.al2023_ami.value
  instance_type          = var.instance_type
  subnet_id              = var.subnet_id
  private_ip             = var.private_ip
  vpc_security_group_ids = [aws_security_group.vault.id]
  iam_instance_profile   = aws_iam_instance_profile.vault.name

  user_data = templatefile("${path.module}/templates/user-data.sh.tftpl", {
    region          = var.aws_region
    kms_key_id      = aws_kms_key.vault_unseal.key_id
    private_ip      = var.private_ip
    volume_id       = aws_ebs_volume.data.id
    ssm_prefix      = local.ssm_prefix
    snapshot_bucket = var.snapshot_bucket_name
  })
  # Never replace the production Vault instance because this bootstrap template
  # changed. Live configuration is reconciled explicitly through SSM; a future,
  # explicitly-authorised instance recreation receives the current template.
  user_data_replace_on_change = false

  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  root_block_device {
    volume_size = 8
    volume_type = "gp3"
    encrypted   = true
  }

  tags = { Name = local.name }

  lifecycle {
    # A newer AMI must not re-create Vault on the next apply.
    ignore_changes = [ami, user_data]
  }
}

resource "aws_volume_attachment" "data" {
  count = var.instance_enabled ? 1 : 0

  device_name                    = "/dev/sdf"
  volume_id                      = aws_ebs_volume.data.id
  instance_id                    = aws_instance.vault[0].id
  stop_instance_before_detaching = true
}
