resource "aws_secretsmanager_secret" "redis" {
  name                    = "project-bedrock/cart-redis"
  recovery_window_in_days = 0 # allows destroy then re-create with the same name
}

resource "aws_secretsmanager_secret_version" "redis" {
  secret_id     = aws_secretsmanager_secret.redis.id
  secret_string = "${aws_elasticache_cluster.redis.cache_nodes[0].address}:6379"
}