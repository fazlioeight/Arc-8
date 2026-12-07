# Read by terraform/app through terraform_remote_state.

output "env" { value = var.env }
output "vpc_id" { value = var.vpc_id }
output "private_subnet_ids" { value = var.private_subnet_ids }
output "cluster_name" { value = aws_ecs_cluster.this.name }
output "https_listener_arn" { value = local.https_listener_arn }

output "alb_dns_name" {
  description = "Point the GoDaddy CNAME for host_name at this (not used in dev)"
  value       = var.create_edge ? aws_lb.this[0].dns_name : null
}

output "certificate_validation_records" {
  description = "Add these CNAMEs at GoDaddy so the certificate can be issued"
  value = local.request_cert ? [
    for o in aws_acm_certificate.this[0].domain_validation_options : {
      name  = o.resource_record_name
      type  = o.resource_record_type
      value = o.resource_record_value
    }
  ] : []
}

output "security_group_ids" {
  value = {
    frontend  = aws_security_group.frontend.id
    backend   = aws_security_group.backend.id
    migration = aws_security_group.migration.id
    db        = aws_security_group.db.id
    cache     = aws_security_group.cache.id
    efs       = aws_security_group.efs.id
  }
}

output "ecr_repository_urls" {
  value = { for k, r in aws_ecr_repository.this : k => r.repository_url }
}

output "documents_bucket" { value = aws_s3_bucket.documents.bucket }
output "app_secret_arn" { value = aws_secretsmanager_secret.app_secret_key.arn }
output "anthropic_secret_arn" { value = aws_secretsmanager_secret.anthropic_api_key.arn }

output "log_groups" {
  value = { for k, g in aws_cloudwatch_log_group.app : k => g.name }
}

output "task_exec_role_arn" { value = "arn:aws:iam::${var.account_id}:role/${local.exec_role}" }
output "backend_task_role_arn" { value = "arn:aws:iam::${var.account_id}:role/${local.backend_role}" }

output "db_endpoint" { value = aws_db_instance.this.address }
output "db_port" { value = aws_db_instance.this.port }
output "db_name" { value = aws_db_instance.this.db_name }
output "db_secret_arn" { value = aws_db_instance.this.master_user_secret[0].secret_arn }

output "efs_id" { value = aws_efs_file_system.this.id }
output "efs_access_point_id" { value = aws_efs_access_point.app_data.id }

output "cache_endpoint" {
  value = var.create_elasticache ? aws_elasticache_replication_group.this[0].primary_endpoint_address : ""
}

output "use_cache_sidecar" { value = !var.create_elasticache }
