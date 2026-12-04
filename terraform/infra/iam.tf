# Application IAM roles - created here in dev only (create_iam_roles = true), with the
# PlatformDeveloperBoundary that dev requires. The deploy role cannot create IAM roles,
# so in test, uat and prod AltDigital creates the same roles (same names) on request,
# and the dev roles must be changed by hand with your SSO login, not by the pipeline.

locals {
  boundary_arn = "arn:aws:iam::${var.account_id}:policy/PlatformDeveloperBoundary"
  exec_role    = "${local.name}-task-exec"
  backend_role = "${local.name}-backend-task"
}

data "aws_iam_policy_document" "ecs_tasks_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [var.account_id]
    }
  }
}

resource "aws_iam_role" "task_exec" {
  count                = var.create_iam_roles ? 1 : 0
  name                 = local.exec_role
  description          = "ECS agent - pull images, write logs, inject arc8 and RDS-managed secrets"
  assume_role_policy   = data.aws_iam_policy_document.ecs_tasks_trust.json
  permissions_boundary = local.boundary_arn
  tags                 = { Service = "security" }
}

resource "aws_iam_role_policy_attachment" "task_exec_managed" {
  count      = var.create_iam_roles ? 1 : 0
  role       = aws_iam_role.task_exec[0].name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

resource "aws_iam_role_policy" "task_exec_secrets" {
  count = var.create_iam_roles ? 1 : 0
  name  = "read-arc8-secrets"
  role  = aws_iam_role.task_exec[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect = "Allow"
        Action = "secretsmanager:GetSecretValue"
        Resource = [
          "arn:aws:secretsmanager:${var.region}:${var.account_id}:secret:arc8/${var.env}/*",
          "arn:aws:secretsmanager:${var.region}:${var.account_id}:secret:rds!db-*",
        ]
      },
      {
        Effect   = "Allow"
        Action   = "kms:Decrypt"
        Resource = data.aws_kms_alias.secrets.target_key_arn
      },
    ]
  })
}

resource "aws_iam_role" "backend_task" {
  count                = var.create_iam_roles ? 1 : 0
  name                 = local.backend_role
  description          = "Backend application - documents bucket, EFS, ECS Exec"
  assume_role_policy   = data.aws_iam_policy_document.ecs_tasks_trust.json
  permissions_boundary = local.boundary_arn
  tags                 = { Service = "security" }
}

resource "aws_iam_role_policy" "backend_task" {
  count = var.create_iam_roles ? 1 : 0
  name  = "arc8-backend"
  role  = aws_iam_role.backend_task[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["s3:ListBucket"], Resource = aws_s3_bucket.documents.arn },
      { Effect = "Allow", Action = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"], Resource = "${aws_s3_bucket.documents.arn}/*" },
      { Effect = "Allow", Action = ["kms:Decrypt", "kms:GenerateDataKey"], Resource = data.aws_kms_alias.storage.target_key_arn },
      {
        Effect    = "Allow"
        Action    = ["elasticfilesystem:ClientMount", "elasticfilesystem:ClientWrite"]
        Resource  = "*"
        Condition = { StringEquals = { "aws:ResourceTag/Application" = "arc8" } }
      },
      {
        Effect = "Allow"
        Action = [
          "ssmmessages:CreateControlChannel", "ssmmessages:CreateDataChannel",
          "ssmmessages:OpenControlChannel", "ssmmessages:OpenDataChannel",
        ]
        Resource = "*"
      },
    ]
  })
}

resource "aws_iam_role" "healthcheck" {
  count                = var.create_iam_roles && var.create_healthcheck ? 1 : 0
  name                 = "${local.name}-healthcheck"
  description          = "Scheduled health-check Lambda - writes its own logs only"
  permissions_boundary = local.boundary_arn
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "lambda.amazonaws.com" }
    }]
  })
  tags = { Service = "observability" }
}

resource "aws_iam_role_policy" "healthcheck_logs" {
  count = var.create_iam_roles && var.create_healthcheck ? 1 : 0
  name  = "write-own-logs"
  role  = aws_iam_role.healthcheck[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = ["logs:CreateLogStream", "logs:PutLogEvents"]
      Resource = "${aws_cloudwatch_log_group.healthcheck[0].arn}:*"
    }]
  })
}
