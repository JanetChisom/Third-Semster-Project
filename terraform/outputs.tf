output "region" {
  value = var.region
}

output "cluster_name" {
  value = aws_eks_cluster.main.name
}

output "cluster_endpoint" {
  value = aws_eks_cluster.main.endpoint
}

output "vpc_id" {
  value = aws_vpc.main.id
}

output "ecr_repository_prefix" {
  value = trimsuffix(aws_ecr_repository.svc["frontend"].repository_url, "/frontend")
}

output "redis_endpoint" {
  value = aws_elasticache_cluster.redis.cache_nodes[0].address
}

output "redis_secret_name" {
  value = aws_secretsmanager_secret.redis.name
}

output "github_actions_role_arn" {
  value = aws_iam_role.github_actions.arn
}
# pipeline test 1797776429
