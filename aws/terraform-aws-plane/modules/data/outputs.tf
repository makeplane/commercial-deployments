output "kms_key_arn" {
  description = "KMS key ARN."
  value       = aws_kms_key.this.arn
}

output "postgres_host" {
  description = "RDS endpoint: the cluster's writer endpoint, or the instance's address."
  value       = local.postgres_endpoint
}

output "redis_host" {
  description = "ElastiCache primary endpoint."
  value       = aws_elasticache_replication_group.valkey.primary_endpoint_address
}

output "redis_port" {
  description = "ElastiCache port (TLS)."
  value       = aws_elasticache_replication_group.valkey.port
}

output "rabbitmq_host" {
  description = "Amazon MQ AMQPS host."
  value       = local.rabbitmq_host
}

output "bucket_name" {
  description = "Uploads bucket name."
  value       = aws_s3_bucket.uploads.id
}

output "secret_arns" {
  description = "Every Secrets Manager secret Plane reads."
  value = {
    postgres = aws_secretsmanager_secret.postgres.arn
    redis    = aws_secretsmanager_secret.valkey.arn
    rabbitmq = aws_secretsmanager_secret.rabbitmq.arn
    app_keys = local.app_keys_secret_arn
  }
}

output "plane_inputs" {
  description = "Everything the Plane Helm release needs from the data layer."
  value = {
    kms_key_arn = aws_kms_key.this.arn

    bucket_name = aws_s3_bucket.uploads.id
    bucket_arn  = aws_s3_bucket.uploads.arn

    postgres_host       = local.postgres_endpoint
    postgres_port       = local.postgres_port
    postgres_db         = local.postgres_db
    postgres_secret_arn = aws_secretsmanager_secret.postgres.arn

    redis_host       = aws_elasticache_replication_group.valkey.primary_endpoint_address
    redis_port       = aws_elasticache_replication_group.valkey.port
    redis_secret_arn = aws_secretsmanager_secret.valkey.arn

    rabbitmq_host       = local.rabbitmq_host
    rabbitmq_port       = 5671
    rabbitmq_secret_arn = aws_secretsmanager_secret.rabbitmq.arn

    app_keys_secret_arn = local.app_keys_secret_arn
    app_key_names       = keys(local.app_key_lengths)

    opensearch_enabled     = local.opensearch_enabled
    opensearch_endpoint    = local.opensearch_enabled ? aws_opensearch_domain.this[0].endpoint : null
    opensearch_domain_name = local.opensearch_enabled ? aws_opensearch_domain.this[0].domain_name : null
    opensearch_domain_arn  = local.opensearch_enabled ? aws_opensearch_domain.this[0].arn : null
    opensearch_prefix      = var.opensearch.index_prefix
  }

  # The nodes must be able to reach the services before Plane's DB-init Job and workloads start.
  depends_on = [
    aws_vpc_security_group_ingress_rule.postgres,
    aws_vpc_security_group_ingress_rule.valkey,
    aws_vpc_security_group_ingress_rule.rabbitmq,
    aws_vpc_security_group_ingress_rule.opensearch,
  ]
}
