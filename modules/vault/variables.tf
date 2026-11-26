variable "project_name" {
  type = string
}

variable "aws_region" {
  type = string
}

variable "vpc_id" {
  type = string
}

variable "vpc_cidr" {
  type = string
}

variable "subnet_id" {
  type = string
}

variable "availability_zone" {
  description = "AZ of subnet_id (the data volume must be in the same AZ)"
  type        = string
}

variable "private_ip" {
  type = string
}

variable "instance_type" {
  type = string
}

variable "instance_enabled" {
  type = bool
}

variable "data_volume_size" {
  type = number
}

variable "snapshot_bucket_name" {
  type = string
}

variable "snapshot_bucket_arn" {
  type = string
}
