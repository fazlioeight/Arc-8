# Scheduled health check: a small Lambda calls https://<host>/health/ready every 5 minutes
# and fails unless it gets 200; an alarm fires after two failures in a row.
# Replaces a CloudWatch Synthetics canary, which is blocked in uat and prod (guide 4.16).

locals {
  healthcheck_role_arn = var.create_iam_roles ? (
    var.create_healthcheck ? aws_iam_role.healthcheck[0].arn : ""
  ) : "arn:aws:iam::${var.account_id}:role/${local.name}-healthcheck"
}

data "archive_file" "healthcheck" {
  type        = "zip"
  output_path = "${path.module}/.build/healthcheck.zip"

  source {
    filename = "index.py"
    content  = <<-PY
      import os, time, urllib.request

      def handler(event, context):
          url = os.environ["CHECK_URL"]
          start = time.time()
          req = urllib.request.Request(url, headers={"User-Agent": "arc8-healthcheck"})
          with urllib.request.urlopen(req, timeout=10) as r:
              status = r.status
          ms = int((time.time() - start) * 1000)
          print({"url": url, "status": status, "ms": ms})
          if status != 200:
              raise RuntimeError(f"health check returned {status}")
          return {"status": status, "ms": ms}
    PY
  }
}

resource "aws_cloudwatch_log_group" "healthcheck" {
  count             = var.create_healthcheck ? 1 : 0
  name              = "${local.name}/healthcheck"
  retention_in_days = 30
  tags              = { Service = "observability" }
}

resource "aws_lambda_function" "healthcheck" {
  count            = var.create_healthcheck ? 1 : 0
  function_name    = "${local.name}-healthcheck"
  role             = local.healthcheck_role_arn
  runtime          = "python3.12"
  architectures    = ["arm64"]
  handler          = "index.handler"
  timeout          = 15
  memory_size      = 128
  filename         = data.archive_file.healthcheck.output_path
  source_code_hash = data.archive_file.healthcheck.output_base64sha256

  environment {
    variables = { CHECK_URL = "https://${var.host_name}/health/ready" }
  }

  logging_config {
    log_format = "Text"
    log_group  = aws_cloudwatch_log_group.healthcheck[0].name
  }

  tags = { Service = "observability" }
}

resource "aws_cloudwatch_event_rule" "healthcheck" {
  count               = var.create_healthcheck ? 1 : 0
  name                = "${local.name}-healthcheck-5min"
  schedule_expression = "rate(5 minutes)"
}

resource "aws_cloudwatch_event_target" "healthcheck" {
  count = var.create_healthcheck ? 1 : 0
  rule  = aws_cloudwatch_event_rule.healthcheck[0].name
  arn   = aws_lambda_function.healthcheck[0].arn
}

resource "aws_lambda_permission" "healthcheck" {
  count         = var.create_healthcheck ? 1 : 0
  statement_id  = "AllowEventBridge"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.healthcheck[0].function_name
  principal     = "events.amazonaws.com"
  source_arn    = aws_cloudwatch_event_rule.healthcheck[0].arn
}

resource "aws_cloudwatch_metric_alarm" "healthcheck" {
  count               = var.create_healthcheck ? 1 : 0
  alarm_name          = "${local.name}-healthcheck-failing"
  alarm_description   = "https://${var.host_name}/health/ready failed two checks in a row"
  namespace           = "AWS/Lambda"
  metric_name         = "Errors"
  dimensions          = { FunctionName = aws_lambda_function.healthcheck[0].function_name }
  statistic           = "Sum"
  period              = 300
  evaluation_periods  = 2
  datapoints_to_alarm = 2
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = var.alarm_topic_arn == "" ? [] : [var.alarm_topic_arn]
  ok_actions          = var.alarm_topic_arn == "" ? [] : [var.alarm_topic_arn]
}
