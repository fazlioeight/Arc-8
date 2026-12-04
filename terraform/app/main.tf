# Arc8 app layer: target groups, ALB rules, task definitions (frontend, backend, migration)
# and the two Fargate services. Applied on every deploy by scripts/ecs-deploy.sh, which sets
# migration_image_tag first, runs the migration, then sets service_image_tag.

terraform {
  required_version = ">= 1.11"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
  # key = arc8/<env>/app.tfstate (scripts/tf-init.sh)
  backend "s3" {}
}

provider "aws" {
  region              = var.region
  allowed_account_ids = [var.account_id]
  default_tags {
    tags = {
      Owner              = "arc8-${var.env}-team"
      Application        = "arc8"
      DataClassification = { dev = "internal", test = "internal", uat = "confidential", prod = "regulated" }[var.env]
      "platform-layer"   = "application"
      Environment        = var.env
      ManagedBy          = "terraform"
    }
  }
}

data "terraform_remote_state" "infra" {
  backend = "s3"
  config = {
    bucket = var.state_bucket
    key    = "arc8/${var.env}/infra.tfstate"
    region = var.region
  }
}

locals {
  infra    = data.terraform_remote_state.infra.outputs
  name     = "arc8-${var.env}"
  registry = "${var.account_id}.dkr.ecr.${var.region}.amazonaws.com"
  sidecar  = local.infra.use_cache_sidecar

  redis_url = local.sidecar ? "redis://localhost:6379/0" : "rediss://${local.infra.cache_endpoint}:6379/0"

  db_environment = [
    { name = "APP_ENV", value = var.env },
    { name = "AWS_REGION", value = var.region },
    { name = "DB_HOST", value = local.infra.db_endpoint },
    { name = "DB_PORT", value = tostring(local.infra.db_port) },
    { name = "DB_NAME", value = local.infra.db_name },
    { name = "DB_SSLMODE", value = "require" },
  ]

  db_secrets = [
    { name = "DB_USERNAME", valueFrom = "${local.infra.db_secret_arn}:username::" },
    { name = "DB_PASSWORD", valueFrom = "${local.infra.db_secret_arn}:password::" },
    { name = "APP_SECRET_KEY", valueFrom = local.infra.app_secret_arn },
  ]

  log_options = { for k, g in local.infra.log_groups : k => {
    "awslogs-group"         = g
    "awslogs-region"        = var.region
    "awslogs-stream-prefix" = k
  } }

  cache_container = {
    name      = "cache"
    image     = "${local.registry}/arc8-valkey:8-alpine"
    essential = true
    command   = ["valkey-server", "--save", "", "--appendonly", "no", "--bind", "127.0.0.1"]
    healthCheck = {
      command     = ["CMD-SHELL", "valkey-cli -h 127.0.0.1 ping | grep -q PONG"]
      interval    = 10
      timeout     = 5
      retries     = 3
      startPeriod = 5
    }
    logConfiguration = { logDriver = "awslogs", options = merge(local.log_options["backend"], { "awslogs-stream-prefix" = "cache" }) }
  }

  backend_container = {
    name         = "backend"
    image        = "${local.registry}/arc8-backend:${var.service_image_tag}"
    essential    = true
    portMappings = [{ containerPort = var.backend_port, protocol = "tcp" }]
    mountPoints  = [{ sourceVolume = "app-data", containerPath = var.app_data_path, readOnly = false }]
    dependsOn    = local.sidecar ? [{ containerName = "cache", condition = "HEALTHY" }] : []
    environment = concat(local.db_environment, [
      { name = "REDIS_URL", value = local.redis_url },
      { name = "S3_BUCKET", value = local.infra.documents_bucket },
      { name = "APP_DATA_DIR", value = var.app_data_path },
    ])
    secrets = concat(local.db_secrets, [
      { name = "ANTHROPIC_API_KEY", valueFrom = local.infra.anthropic_secret_arn },
    ])
    logConfiguration = { logDriver = "awslogs", options = local.log_options["backend"] }
  }
}

# ------------------------------------------------------------------ target groups + rules
resource "aws_lb_target_group" "frontend" {
  name                 = "${local.name}-fe-tg"
  target_type          = "ip"
  protocol             = "HTTP"
  port                 = var.frontend_port
  vpc_id               = local.infra.vpc_id
  deregistration_delay = 30

  health_check {
    path    = var.frontend_health_path
    matcher = "200-399"
  }

  tags = { Service = "frontend" }
}

resource "aws_lb_target_group" "backend" {
  name                 = "${local.name}-be-tg"
  target_type          = "ip"
  protocol             = "HTTP"
  port                 = var.backend_port
  vpc_id               = local.infra.vpc_id
  deregistration_delay = 30

  health_check {
    path    = var.backend_health_path
    matcher = "200"
  }

  tags = { Service = "backend" }
}

resource "aws_lb_listener_rule" "backend" {
  listener_arn = local.infra.https_listener_arn
  priority     = var.backend_rule_priority

  condition {
    host_header {
      values = [var.host_name]
    }
  }
  condition {
    path_pattern {
      values = var.backend_path_patterns
    }
  }

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.backend.arn
  }
}

resource "aws_lb_listener_rule" "frontend" {
  listener_arn = local.infra.https_listener_arn
  priority     = var.frontend_rule_priority

  condition {
    host_header {
      values = [var.host_name]
    }
  }

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.frontend.arn
  }
}

# ------------------------------------------------------------------ task definitions
resource "aws_ecs_task_definition" "frontend" {
  family                   = "${local.name}-frontend"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.frontend_cpu
  memory                   = var.frontend_memory
  execution_role_arn       = local.infra.task_exec_role_arn

  runtime_platform {
    cpu_architecture        = var.cpu_architecture
    operating_system_family = "LINUX"
  }

  container_definitions = jsonencode([{
    name             = "frontend"
    image            = "${local.registry}/arc8-frontend:${var.service_image_tag}"
    essential        = true
    portMappings     = [{ containerPort = var.frontend_port, protocol = "tcp" }]
    environment      = [{ name = "APP_ENV", value = var.env }]
    logConfiguration = { logDriver = "awslogs", options = local.log_options["frontend"] }
  }])

  tags = { Service = "frontend" }
}

resource "aws_ecs_task_definition" "backend" {
  family                   = "${local.name}-backend"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.backend_cpu
  memory                   = var.backend_memory
  execution_role_arn       = local.infra.task_exec_role_arn
  task_role_arn            = local.infra.backend_task_role_arn

  runtime_platform {
    cpu_architecture        = var.cpu_architecture
    operating_system_family = "LINUX"
  }

  volume {
    name = "app-data"
    efs_volume_configuration {
      file_system_id     = local.infra.efs_id
      transit_encryption = "ENABLED"
      authorization_config {
        access_point_id = local.infra.efs_access_point_id
        iam             = "ENABLED"
      }
    }
  }

  container_definitions = jsonencode(
    concat([local.backend_container], local.sidecar ? [local.cache_container] : [])
  )

  tags = { Service = "backend" }
}

resource "aws_ecs_task_definition" "migration" {
  family                   = "${local.name}-migration"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = "512"
  memory                   = "1024"
  execution_role_arn       = local.infra.task_exec_role_arn
  task_role_arn            = local.infra.backend_task_role_arn

  runtime_platform {
    cpu_architecture        = var.cpu_architecture
    operating_system_family = "LINUX"
  }

  container_definitions = jsonencode([{
    name             = "migration"
    image            = "${local.registry}/arc8-backend:${var.migration_image_tag}"
    essential        = true
    command          = var.migration_command
    environment      = local.db_environment
    secrets          = local.db_secrets
    logConfiguration = { logDriver = "awslogs", options = local.log_options["migration"] }
  }])

  tags = { Service = "backend" }
}

# ------------------------------------------------------------------ services
resource "aws_ecs_service" "frontend" {
  name                              = "${local.name}-frontend"
  cluster                           = local.infra.cluster_name
  task_definition                   = aws_ecs_task_definition.frontend.arn
  desired_count                     = var.frontend_desired_count
  propagate_tags                    = "SERVICE"
  enable_ecs_managed_tags           = true
  health_check_grace_period_seconds = 60
  wait_for_steady_state             = true

  capacity_provider_strategy {
    capacity_provider = "FARGATE"
    weight            = 1
  }

  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200
  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  network_configuration {
    subnets          = local.infra.private_subnet_ids
    security_groups  = [local.infra.security_group_ids["frontend"]]
    assign_public_ip = false
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.frontend.arn
    container_name   = "frontend"
    container_port   = var.frontend_port
  }

  tags       = { Service = "frontend" }
  depends_on = [aws_lb_listener_rule.frontend]
}

resource "aws_ecs_service" "backend" {
  name                              = "${local.name}-backend"
  cluster                           = local.infra.cluster_name
  task_definition                   = aws_ecs_task_definition.backend.arn
  desired_count                     = var.backend_desired_count
  propagate_tags                    = "SERVICE"
  enable_ecs_managed_tags           = true
  enable_execute_command            = true
  health_check_grace_period_seconds = 90
  wait_for_steady_state             = true

  capacity_provider_strategy {
    capacity_provider = "FARGATE"
    weight            = 1
  }

  deployment_minimum_healthy_percent = 100
  deployment_maximum_percent         = 200
  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  network_configuration {
    subnets          = local.infra.private_subnet_ids
    security_groups  = [local.infra.security_group_ids["backend"]]
    assign_public_ip = false
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.backend.arn
    container_name   = "backend"
    container_port   = var.backend_port
  }

  tags       = { Service = "backend" }
  depends_on = [aws_lb_listener_rule.backend]
}
