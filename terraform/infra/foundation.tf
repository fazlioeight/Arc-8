# Foundation: security groups, ECR, documents bucket, secrets, log groups, ECS cluster.

locals {
  use_cache_sidecar = contains(["dev", "test"], var.env)
}

# ------------------------------------------------------------------ security groups
resource "aws_security_group" "frontend" {
  name        = "${local.name}-frontend-sg"
  description = "Frontend tasks - only the ALB may connect"
  vpc_id      = var.vpc_id
  tags        = { Name = "${local.name}-frontend-sg", Service = "frontend" }
}

resource "aws_security_group" "backend" {
  name        = "${local.name}-backend-sg"
  description = "Backend tasks - only the ALB may connect"
  vpc_id      = var.vpc_id
  tags        = { Name = "${local.name}-backend-sg", Service = "backend" }
}

resource "aws_security_group" "migration" {
  name        = "${local.name}-migration-sg"
  description = "One-off migration task - no inbound"
  vpc_id      = var.vpc_id
  tags        = { Name = "${local.name}-migration-sg", Service = "backend" }
}

resource "aws_security_group" "db" {
  name        = "${local.name}-db-sg"
  description = "PostgreSQL - backend and migration task only"
  vpc_id      = var.vpc_id
  tags        = { Name = "${local.name}-db-sg", Service = "database" }
}

resource "aws_security_group" "cache" {
  name        = "${local.name}-cache-sg"
  description = "ElastiCache Valkey (uat, prod) - backend only"
  vpc_id      = var.vpc_id
  tags        = { Name = "${local.name}-cache-sg", Service = "cache" }
}

resource "aws_security_group" "efs" {
  name        = "${local.name}-efs-sg"
  description = "EFS NFS - backend only"
  vpc_id      = var.vpc_id
  tags        = { Name = "${local.name}-efs-sg", Service = "storage" }
}

resource "aws_vpc_security_group_ingress_rule" "alb_to_frontend" {
  security_group_id            = aws_security_group.frontend.id
  referenced_security_group_id = local.alb_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = var.frontend_port
  to_port                      = var.frontend_port
  description                  = "ALB to frontend"
}

resource "aws_vpc_security_group_ingress_rule" "alb_to_backend" {
  security_group_id            = aws_security_group.backend.id
  referenced_security_group_id = local.alb_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = var.backend_port
  to_port                      = var.backend_port
  description                  = "ALB to backend"
}

resource "aws_vpc_security_group_ingress_rule" "db_from" {
  for_each = {
    backend   = aws_security_group.backend.id
    migration = aws_security_group.migration.id
  }
  security_group_id            = aws_security_group.db.id
  referenced_security_group_id = each.value
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  description                  = "${each.key} to PostgreSQL"
}

resource "aws_vpc_security_group_ingress_rule" "cache_from_backend" {
  security_group_id            = aws_security_group.cache.id
  referenced_security_group_id = aws_security_group.backend.id
  ip_protocol                  = "tcp"
  from_port                    = 6379
  to_port                      = 6379
  description                  = "Backend to cache"
}

resource "aws_vpc_security_group_ingress_rule" "efs_from_backend" {
  security_group_id            = aws_security_group.efs.id
  referenced_security_group_id = aws_security_group.backend.id
  ip_protocol                  = "tcp"
  from_port                    = 2049
  to_port                      = 2049
  description                  = "Backend to EFS"
}

# Tasks need outbound HTTPS (ECR, Secrets Manager, Logs, Claude API through NAT) and the data ports.
resource "aws_vpc_security_group_egress_rule" "tasks_all" {
  for_each = {
    frontend  = aws_security_group.frontend.id
    backend   = aws_security_group.backend.id
    migration = aws_security_group.migration.id
  }
  security_group_id = each.value
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
  description       = "Outbound from ${each.key} tasks"
}

# ------------------------------------------------------------------ ECR
locals {
  ecr_repos = concat(["arc8-frontend", "arc8-backend"], local.use_cache_sidecar ? ["arc8-valkey"] : [])
}

resource "aws_ecr_repository" "this" {
  for_each             = toset(local.ecr_repos)
  name                 = each.key
  image_tag_mutability = each.key == "arc8-valkey" ? "MUTABLE" : "IMMUTABLE"

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "AES256"
  }

  tags = { Service = trimprefix(each.key, "arc8-") == "valkey" ? "cache" : trimprefix(each.key, "arc8-") }
}

resource "aws_ecr_lifecycle_policy" "keep_30" {
  for_each   = aws_ecr_repository.this
  repository = each.value.name
  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Keep the last 30 images"
      selection    = { tagStatus = "any", countType = "imageCountMoreThan", countNumber = 30 }
      action       = { type = "expire" }
    }]
  })
}

# ------------------------------------------------------------------ documents bucket
resource "aws_s3_bucket" "documents" {
  bucket = "${local.name}-documents-${var.account_id}"
  tags   = { Service = "storage" }

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_versioning" "documents" {
  bucket = aws_s3_bucket.documents.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "documents" {
  bucket = aws_s3_bucket.documents.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = data.aws_kms_alias.storage.target_key_arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_public_access_block" "documents" {
  bucket                  = aws_s3_bucket.documents.id
  block_public_acls       = true
  ignore_public_acls      = true
  block_public_policy     = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "documents" {
  bucket = aws_s3_bucket.documents.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_policy" "documents" {
  bucket = aws_s3_bucket.documents.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenyInsecureTransport"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [aws_s3_bucket.documents.arn, "${aws_s3_bucket.documents.arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })
  depends_on = [aws_s3_bucket_public_access_block.documents]
}

# ------------------------------------------------------------------ secrets
# The signing key is generated inside AWS and written with a write-only argument,
# so the value never enters the Terraform state.
ephemeral "aws_secretsmanager_random_password" "app_secret" {
  password_length     = 64
  exclude_punctuation = true
}

resource "aws_secretsmanager_secret" "app_secret_key" {
  name        = "arc8/${var.env}/app-secret-key"
  description = "Application signing key, generated inside AWS"
  kms_key_id  = data.aws_kms_alias.secrets.target_key_arn
  tags        = { Service = "backend" }
}

resource "aws_secretsmanager_secret_version" "app_secret_key" {
  secret_id                = aws_secretsmanager_secret.app_secret_key.id
  secret_string_wo         = ephemeral.aws_secretsmanager_random_password.app_secret.random_password
  secret_string_wo_version = 1 # bump to rotate
}

# Value set after creation: dev by hand, test/uat/prod by a secrets custodian. Never in git or state.
resource "aws_secretsmanager_secret" "anthropic_api_key" {
  name        = "arc8/${var.env}/anthropic-api-key"
  description = "Claude API key - value set after creation, never in git"
  kms_key_id  = data.aws_kms_alias.secrets.target_key_arn
  tags        = { Service = "backend" }
}

# ------------------------------------------------------------------ logs + cluster
# Named arc8-<env>/... so they fall inside the deploy role's arc8-* scope.
resource "aws_cloudwatch_log_group" "app" {
  for_each          = toset(["frontend", "backend", "migration"])
  name              = "${local.name}/${each.key}"
  retention_in_days = var.log_retention_days
  tags              = { Service = "observability" }
}

resource "aws_ecs_cluster" "this" {
  name = local.name

  setting {
    name  = "containerInsights"
    value = "enabled"
  }

  configuration {
    execute_command_configuration {
      logging = "DEFAULT"
    }
  }

  tags = { Service = "backend" }
}

resource "aws_ecs_cluster_capacity_providers" "this" {
  cluster_name       = aws_ecs_cluster.this.name
  capacity_providers = ["FARGATE", "FARGATE_SPOT"]

  default_capacity_provider_strategy {
    capacity_provider = "FARGATE"
    weight            = 1
  }
}
