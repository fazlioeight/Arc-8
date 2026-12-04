# Edge: ALB, ALB security group, HTTP->HTTPS redirect, HTTPS listener, ACM certificate, WAF.
# Not created in dev (create_edge = false): dev reuses arc8-alb, arc8-alb-waf and its certificate.

locals {
  request_cert = var.create_edge && var.certificate_arn == ""

  https_listener_arn    = var.create_edge ? aws_lb_listener.https[0].arn : data.aws_lb_listener.existing[0].arn
  alb_security_group_id = var.create_edge ? aws_security_group.alb[0].id : var.existing_alb_security_group_id
}

# Dev: look up the hand-built ALB's 443 listener by name
data "aws_lb" "existing" {
  count = var.create_edge ? 0 : 1
  name  = var.existing_alb_name
}

data "aws_lb_listener" "existing" {
  count             = var.create_edge ? 0 : 1
  load_balancer_arn = data.aws_lb.existing[0].arn
  port              = 443
}

resource "aws_acm_certificate" "this" {
  count             = local.request_cert ? 1 : 0
  domain_name       = var.host_name
  validation_method = "DNS"

  lifecycle {
    create_before_destroy = true
  }
}

# Waits until the CNAME from output.certificate_validation_records is added at GoDaddy.
# The pipeline applies the certificate alone first and prints the record.
resource "aws_acm_certificate_validation" "this" {
  count           = local.request_cert ? 1 : 0
  certificate_arn = aws_acm_certificate.this[0].arn

  timeouts {
    create = "60m"
  }
}

resource "aws_security_group" "alb" {
  count       = var.create_edge ? 1 : 0
  name        = "${local.name}-alb-sg"
  description = "Public ALB - HTTP and HTTPS from the internet"
  vpc_id      = var.vpc_id

  ingress {
    description = "HTTPS"
    from_port   = 443
    to_port     = 443
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    description = "HTTP, redirected to HTTPS"
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    description = "To targets in the VPC"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { Name = "${local.name}-alb-sg", Service = "network" }
}

resource "aws_lb" "this" {
  count                      = var.create_edge ? 1 : 0
  name                       = "${local.name}-alb"
  load_balancer_type         = "application"
  internal                   = false
  subnets                    = var.public_subnet_ids
  security_groups            = [aws_security_group.alb[0].id]
  drop_invalid_header_fields = true
  idle_timeout               = 120

  tags = { Service = "network" }
}

resource "aws_lb_listener" "http" {
  count             = var.create_edge ? 1 : 0
  load_balancer_arn = aws_lb.this[0].arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type = "redirect"
    redirect {
      protocol    = "HTTPS"
      port        = "443"
      status_code = "HTTP_301"
    }
  }
}

resource "aws_lb_listener" "https" {
  count             = var.create_edge ? 1 : 0
  load_balancer_arn = aws_lb.this[0].arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = local.request_cert ? aws_acm_certificate_validation.this[0].certificate_arn : var.certificate_arn

  default_action {
    type = "fixed-response"
    fixed_response {
      content_type = "text/plain"
      message_body = "Not found"
      status_code  = "404"
    }
  }
}

resource "aws_wafv2_web_acl" "alb" {
  count = var.create_edge ? 1 : 0
  name  = "${local.name}-alb-waf"
  scope = "REGIONAL"

  default_action {
    allow {}
  }

  rule {
    name     = "RateLimitPerIP"
    priority = 0
    action {
      block {}
    }
    statement {
      rate_based_statement {
        limit                 = var.waf_rate_limit
        evaluation_window_sec = 300
        aggregate_key_type    = "IP"
      }
    }
    visibility_config {
      sampled_requests_enabled   = true
      cloudwatch_metrics_enabled = true
      metric_name                = "RateLimit"
    }
  }

  rule {
    name     = "IpReputation"
    priority = 1
    override_action {
      none {}
    }
    statement {
      managed_rule_group_statement {
        vendor_name = "AWS"
        name        = "AWSManagedRulesAmazonIpReputationList"
      }
    }
    visibility_config {
      sampled_requests_enabled   = true
      cloudwatch_metrics_enabled = true
      metric_name                = "IpRep"
    }
  }

  rule {
    name     = "CommonRuleSet"
    priority = 2
    override_action {
      none {}
    }
    statement {
      managed_rule_group_statement {
        vendor_name = "AWS"
        name        = "AWSManagedRulesCommonRuleSet"
        # Count, not block, so document uploads larger than 8 KB work
        rule_action_override {
          name = "SizeRestrictions_BODY"
          action_to_use {
            count {}
          }
        }
      }
    }
    visibility_config {
      sampled_requests_enabled   = true
      cloudwatch_metrics_enabled = true
      metric_name                = "CRS"
    }
  }

  rule {
    name     = "KnownBadInputs"
    priority = 3
    override_action {
      none {}
    }
    statement {
      managed_rule_group_statement {
        vendor_name = "AWS"
        name        = "AWSManagedRulesKnownBadInputsRuleSet"
      }
    }
    visibility_config {
      sampled_requests_enabled   = true
      cloudwatch_metrics_enabled = true
      metric_name                = "BadInputs"
    }
  }

  rule {
    name     = "SQLi"
    priority = 4
    override_action {
      none {}
    }
    statement {
      managed_rule_group_statement {
        vendor_name = "AWS"
        name        = "AWSManagedRulesSQLiRuleSet"
      }
    }
    visibility_config {
      sampled_requests_enabled   = true
      cloudwatch_metrics_enabled = true
      metric_name                = "SQLi"
    }
  }

  rule {
    name     = "Linux"
    priority = 5
    override_action {
      none {}
    }
    statement {
      managed_rule_group_statement {
        vendor_name = "AWS"
        name        = "AWSManagedRulesLinuxRuleSet"
      }
    }
    visibility_config {
      sampled_requests_enabled   = true
      cloudwatch_metrics_enabled = true
      metric_name                = "Linux"
    }
  }

  visibility_config {
    sampled_requests_enabled   = true
    cloudwatch_metrics_enabled = true
    metric_name                = "${local.name}-alb-waf"
  }

  tags = { Service = "security" }
}

resource "aws_wafv2_web_acl_association" "alb" {
  count        = var.create_edge ? 1 : 0
  resource_arn = aws_lb.this[0].arn
  web_acl_arn  = aws_wafv2_web_acl.alb[0].arn
}
