variable "psn_alert_email" {
  description = "SNS recipient. Set in the ignored psn-alerts.auto.tfvars file or via TF_VAR_psn_alert_email."
  type        = string
  sensitive   = true
  nullable    = false

  validation {
    condition     = can(regex("^[^@[:space:],]+@[^@[:space:],]+[.][^@[:space:],]+$", var.psn_alert_email))
    error_message = "Provide one email address for PSN alerts."
  }
}

locals {
  psn_services = toset(["psn-fetcher", "psn-refresher"])
  psn_topic    = "trophyquest-${var.environment}-psn-alerts"
}

resource "aws_sns_topic" "psn_alerts" {
  name = local.psn_topic
}

resource "aws_sns_topic_subscription" "psn_email" {
  topic_arn = aws_sns_topic.psn_alerts.arn
  protocol  = "email"
  endpoint  = var.psn_alert_email
}

resource "aws_cloudwatch_metric_alarm" "psn_ssm" {
  for_each = local.psn_services

  alarm_name          = "trophyquest-${var.environment}-${each.key}-ssm-failure"
  alarm_description   = "Cannot read the PSN credential. Check Outcome in Lambda logs, SSM parameter presence, IAM and KMS permissions."
  namespace           = "TrophyQuest/PSN"
  metric_name         = "SsmFailure"
  dimensions          = { Service = each.key }
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "ignore"
  alarm_actions       = [aws_sns_topic.psn_alerts.arn]
  ok_actions          = [aws_sns_topic.psn_alerts.arn]
}

resource "aws_cloudwatch_metric_alarm" "psn_auth" {
  for_each = local.psn_services

  alarm_name          = "trophyquest-${var.environment}-${each.key}-authentication-failure"
  alarm_description   = "Repeated PSN authentication failure. Check Outcome in Lambda logs. For repeated PsnRejected, verify the session and run scripts/update-npsso.sh if necessary. PsnUnavailable or PsnUnknown does not confirm expiration."
  namespace           = "TrophyQuest/PSN"
  metric_name         = "PsnFailure"
  dimensions          = { Service = each.key }
  statistic           = "Minimum"
  period              = 3600
  evaluation_periods  = 2
  datapoints_to_alarm = 2
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "ignore"
  alarm_actions       = [aws_sns_topic.psn_alerts.arn]
  ok_actions          = [aws_sns_topic.psn_alerts.arn]
}

resource "aws_cloudwatch_metric_alarm" "psn_refresh_errors" {
  alarm_name          = "trophyquest-${var.environment}-psn-refresher-errors"
  alarm_description   = "The PSN refresher reported Lambda errors for three hourly periods. Check logs, timeouts, database connectivity and authentication alarms."
  namespace           = "AWS/Lambda"
  metric_name         = "Errors"
  dimensions          = { FunctionName = "trophyquest-psn-refresher" }
  statistic           = "Sum"
  period              = 3600
  evaluation_periods  = 3
  datapoints_to_alarm = 3
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "ignore"
  alarm_actions       = [aws_sns_topic.psn_alerts.arn]
  ok_actions          = [aws_sns_topic.psn_alerts.arn]
}

resource "aws_cloudwatch_metric_alarm" "psn_npsso_age" {
  for_each = toset(["45", "55"])

  alarm_name          = "trophyquest-${var.environment}-psn-npsso-age-${each.key}d"
  alarm_description   = "The SSM parameter is at least ${each.key} days old. Review the PSN session and rotate with scripts/update-npsso.sh if needed. Age does not establish cookie expiry."
  namespace           = "TrophyQuest/PSN"
  metric_name         = "NpssoAgeDays"
  dimensions          = { Service = "psn-refresher" }
  unit                = "None"
  statistic           = "Maximum"
  period              = 3600
  evaluation_periods  = 1
  threshold           = tonumber(each.key)
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "ignore"
  alarm_actions       = [aws_sns_topic.psn_alerts.arn]
  ok_actions          = [aws_sns_topic.psn_alerts.arn]
}

resource "aws_cloudwatch_metric_alarm" "psn_refresh_inactive" {
  alarm_name          = "trophyquest-${var.environment}-psn-refresher-inactive"
  alarm_description   = "No PSN refresher invocation observed for three hours. Check the schedule, target permissions, throttling and Lambda metric delivery."
  evaluation_periods  = 180
  datapoints_to_alarm = 180
  threshold           = 1
  comparison_operator = "LessThanThreshold"
  treat_missing_data  = "breaching"
  alarm_actions       = [aws_sns_topic.psn_alerts.arn]
  ok_actions          = [aws_sns_topic.psn_alerts.arn]

  # Fill gaps before evaluation so older invocations cannot extend the window.
  metric_query {
    id          = "activity"
    expression  = "FILL(invocations, 0)"
    return_data = true
  }

  metric_query {
    id          = "invocations"
    return_data = false
    metric {
      namespace   = "AWS/Lambda"
      metric_name = "Invocations"
      dimensions  = { FunctionName = "trophyquest-psn-refresher" }
      stat        = "Sum"
      period      = 60
    }
  }
}
