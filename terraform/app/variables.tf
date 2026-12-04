variable "env" {
  type = string
}

variable "account_id" {
  type = string
}

variable "region" {
  type    = string
  default = "us-east-2"
}

variable "state_bucket" {
  type        = string
  description = "arc8-<env>-tfstate-<account> (set by scripts/ecs-deploy.sh)"
}

variable "host_name" {
  type = string
}

variable "service_image_tag" {
  type        = string
  description = "Commit SHA the frontend and backend services run"
}

variable "migration_image_tag" {
  type        = string
  description = "Commit SHA the migration task runs (updated first on each deploy)"
}

variable "cpu_architecture" {
  type    = string
  default = "X86_64"
  validation {
    condition     = contains(["X86_64", "ARM64"], var.cpu_architecture)
    error_message = "X86_64 or ARM64."
  }
}

variable "frontend_port" {
  type    = number
  default = 3000
}

variable "backend_port" {
  type    = number
  default = 8000
}

variable "frontend_health_path" {
  type    = string
  default = "/"
}

variable "backend_health_path" {
  type    = string
  default = "/health/ready"
}

variable "backend_path_patterns" {
  type        = list(string)
  description = "Paths sent to the backend; with the host condition, at most 4 (ALB limit of 5 values per rule)"
  default     = ["/api/*", "/health/*", "/docs", "/openapi.json"]
}

variable "backend_rule_priority" {
  type        = number
  description = "Dev uses 30 so the old EC2 rule (10) wins until cutover; elsewhere 10"
  default     = 10
}

variable "frontend_rule_priority" {
  type    = number
  default = 11
}

variable "frontend_cpu" {
  type    = string
  default = "256"
}

variable "frontend_memory" {
  type    = string
  default = "512"
}

variable "backend_cpu" {
  type    = string
  default = "512"
}

variable "backend_memory" {
  type    = string
  default = "1024"
}

variable "frontend_desired_count" {
  type    = number
  default = 1
}

variable "backend_desired_count" {
  type    = number
  default = 1
}

variable "migration_command" {
  type    = list(string)
  default = ["alembic", "upgrade", "head"]
}

variable "app_data_path" {
  type    = string
  default = "/app/data"
}
