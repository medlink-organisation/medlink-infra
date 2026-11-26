output "vpc_id" {
  value = aws_vpc.main.id
}

output "public_subnet_ids" {
  value = aws_subnet.public[*].id
}

output "public_subnet_azs" {
  value = aws_subnet.public[*].availability_zone
}

output "private_subnet_ids" {
  value = aws_subnet.private[*].id
}

output "eks_cluster_sg_id" {
  value = aws_security_group.eks_cluster.id
}
