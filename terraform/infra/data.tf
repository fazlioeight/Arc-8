# Data tier: RDS PostgreSQL with an RDS-managed master password, EFS for /app/data,
# and ElastiCache Valkey in uat and prod. Data stores are named and protected from
# destroy, so a mistaken change fails instead of replacing them (developer guide 3.2, 4.10).

resource "aws_db_subnet_group" "this" {
  name       = "${local.name}-db-subnets"
  subnet_ids = var.private_subnet_ids
  tags       = { Service = "database" }
}

resource "aws_db_instance" "this" {
  identifier                      = "${local.name}-db"
  engine                          = "postgres"
  engine_version                  = var.db_engine_version
  instance_class                  = var.db_instance_class
  allocated_storage               = var.db_storage_gb
  max_allocated_storage           = 200
  storage_type                    = "gp3"
  storage_encrypted               = true
  kms_key_id                      = data.aws_kms_alias.database.target_key_arn
  multi_az                        = var.db_multi_az
  db_name                         = var.db_name
  username                        = "arc8admin"
  manage_master_user_password     = true
  master_user_secret_kms_key_id   = data.aws_kms_alias.secrets.target_key_arn
  db_subnet_group_name            = aws_db_subnet_group.this.name
  vpc_security_group_ids          = [aws_security_group.db.id]
  publicly_accessible             = false
  backup_retention_period         = var.backup_retention_days
  copy_tags_to_snapshot           = true
  deletion_protection             = var.deletion_protection
  auto_minor_version_upgrade      = true
  enabled_cloudwatch_logs_exports = ["postgresql"]
  skip_final_snapshot             = false
  final_snapshot_identifier       = "${local.name}-db-final"
  apply_immediately               = var.env == "dev" || var.env == "test"
  tags                            = { Service = "database" }

  lifecycle {
    prevent_destroy = true
    ignore_changes  = [engine_version] # minor versions upgrade themselves
  }
}

resource "aws_efs_file_system" "this" {
  encrypted        = true
  kms_key_id       = data.aws_kms_alias.storage.target_key_arn
  performance_mode = "generalPurpose"
  throughput_mode  = "elastic"

  lifecycle_policy {
    transition_to_ia = "AFTER_30_DAYS"
  }

  tags = { Name = "${local.name}-efs", Service = "storage" }

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_efs_backup_policy" "this" {
  file_system_id = aws_efs_file_system.this.id
  backup_policy {
    status = "ENABLED"
  }
}

resource "aws_efs_file_system_policy" "this" {
  file_system_id = aws_efs_file_system.this.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "DenyInsecureTransport"
        Effect    = "Deny"
        Principal = { AWS = "*" }
        Action    = "*"
        Resource  = aws_efs_file_system.this.arn
        Condition = { Bool = { "aws:SecureTransport" = "false" } }
      },
      {
        Sid       = "AllowMountViaMountTarget"
        Effect    = "Allow"
        Principal = { AWS = "*" }
        Action    = ["elasticfilesystem:ClientMount", "elasticfilesystem:ClientWrite"]
        Resource  = aws_efs_file_system.this.arn
        Condition = { Bool = { "elasticfilesystem:AccessedViaMountTarget" = "true" } }
      },
    ]
  })
}

resource "aws_efs_mount_target" "this" {
  for_each        = toset(var.private_subnet_ids)
  file_system_id  = aws_efs_file_system.this.id
  subnet_id       = each.value
  security_groups = [aws_security_group.efs.id]
}

resource "aws_efs_access_point" "app_data" {
  file_system_id = aws_efs_file_system.this.id

  posix_user {
    uid = var.efs_uid
    gid = var.efs_gid
  }

  root_directory {
    path = "/app-data"
    creation_info {
      owner_uid   = var.efs_uid
      owner_gid   = var.efs_gid
      permissions = "750"
    }
  }

  tags = { Name = "${local.name}-app-data", Service = "storage" }
}

resource "aws_elasticache_subnet_group" "this" {
  count      = var.create_elasticache ? 1 : 0
  name       = "${local.name}-cache-subnets"
  subnet_ids = var.private_subnet_ids
}

resource "aws_elasticache_replication_group" "this" {
  count                      = var.create_elasticache ? 1 : 0
  replication_group_id       = "${local.name}-cache"
  description                = "Arc8 Valkey cache"
  engine                     = "valkey"
  engine_version             = "8.0"
  node_type                  = var.cache_node_type
  num_cache_clusters         = 2
  automatic_failover_enabled = true
  multi_az_enabled           = true
  at_rest_encryption_enabled = true
  transit_encryption_enabled = true
  kms_key_id                 = data.aws_kms_alias.storage.target_key_arn
  subnet_group_name          = aws_elasticache_subnet_group.this[0].name
  security_group_ids         = [aws_security_group.cache.id]
  snapshot_retention_limit   = 7
  tags                       = { Service = "cache" }

  lifecycle {
    prevent_destroy = true
  }
}
