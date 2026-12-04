variable "env" {
  type = string
  validation {
    condition     = contains(["dev", "test", "uat", "prod"], var.env)
    error_message = "env must be dev, test, uat or prod."
  }
}

variable "account_id" {
  type        = string
  description = "AWS account for this environment - Terraform refuses to run anywhere else"
}

variable "region" {
  type    = string
  default = "us-east-2"
}

variable "vpc_id" {
  type = string
}

variable "public_subnet_ids" {
  type        = list(string)
  description = "platform-public-a and platform-public-b (only used when create_edge = true)"
  default     = []
}

variable "private_subnet_ids" {
  type        = list(string)
  description = "platform-private-a and platform-private-b, in that order"
  validation {
    condition     = length(var.private_subnet_ids) == 2
    error_message = "Give exactly two private subnets in different AZs."
  }
}

variable "host_name" {
  type        = string
  description = "dev.arc8-mvp.site | test.arc8-mvp.site | uat.arc8-mvp.site | app.arc8-mvp.site"
}

# ------------------------------------------------------------------ edge
variable "create_edge" {
  type        = bool
  description = "false in dev, whose ALB, WAF and certificate were built by hand on 1 Dec"
  default     = true
}

variable "certificate_arn" {
  type        = string
  description = "Existing ACM certificate; empty = request one and wait for its DNS validation"
  default     = ""
}

variable "existing_alb_name" {
  type        = string
  description = "Dev only: name of the hand-built ALB whose 443 listener the services attach to"
  default     = "arc8-alb"
}

variable "existing_alb_security_group_id" {
  type        = string
  description = "Dev only: arc8-alb-sg"
  default     = ""
}

variable "waf_rate_limit" {
  type    = number
  default = 1000
}

# ------------------------------------------------------------------ foundation
variable "create_iam_roles" {
  type        = bool
  description = "true only in dev (roles made with PlatformDeveloperBoundary). Elsewhere AltDigital creates them."
  default     = false
}

variable "frontend_port" {
  type    = number
  default = 3000
}

variable "backend_port" {
  type    = number
  default = 8000
}

variable "log_retention_days" {
  type    = number
  default = 30
}

# ------------------------------------------------------------------ data
variable "db_instance_class" {
  type    = string
  default = "db.t4g.micro"
}

variable "db_multi_az" {
  type    = bool
  default = false
}

variable "db_engine_version" {
  type    = string
  default = "16"
}

variable "db_storage_gb" {
  type    = number
  default = 20
}

variable "db_name" {
  type    = string
  default = "arc8"
}

variable "backup_retention_days" {
  type    = number
  default = 7
}

variable "deletion_protection" {
  type    = bool
  default = false
}

variable "create_elasticache" {
  type    = bool
  default = false
}

variable "cache_node_type" {
  type    = string
  default = "cache.t4g.micro"
}

variable "efs_uid" {
  type    = number
  default = 1000
}

variable "efs_gid" {
  type    = number
  default = 1000
}

# ------------------------------------------------------------------ health check
variable "create_healthcheck" {
  type    = bool
  default = true
}

variable "alarm_topic_arn" {
  type        = string
  description = "Optional SNS topic for alarm notifications"
  default     = ""
}
