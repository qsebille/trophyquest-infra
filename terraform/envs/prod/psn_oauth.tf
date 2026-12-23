resource "aws_dynamodb_table" "psn_oauth" {
  name         = "trophyquest-${var.environment}-psn-oauth"
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "sessionId"

  attribute {
    name = "sessionId"
    type = "S"
  }

  # DynamoDB encrypts by default with an AWS owned key.
  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_ssm_parameter" "psn_oauth_mode" {
  name  = "/trophyquest/psn/oauth-mode"
  type  = "String"
  value = "disabled"

  # Operators own the rollout switch after provisioning.
  lifecycle {
    ignore_changes = [value]
  }
}

resource "aws_iam_role_policy" "psn_oauth" {
  for_each = aws_iam_role_policy.psn_npsso
  name     = "tq-psn-oauth"
  role     = each.key
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = "ssm:GetParameter"
        Resource = aws_ssm_parameter.psn_oauth_mode.arn
      },
      {
        Effect   = "Allow"
        Action   = ["dynamodb:GetItem", "dynamodb:UpdateItem"]
        Resource = aws_dynamodb_table.psn_oauth.arn
        Condition = {
          "ForAllValues:StringEquals" = { "dynamodb:LeadingKeys" = ["default"] }
        }
      }
    ]
  })
}

locals {
  oauth_alarms = {
    store = {
      metric  = "OAuthStoreFailure", statistic = "Maximum", period = 60, threshold = 1
      message = "Cannot read or publish the PSN session. Check DynamoDB, IAM and lease ownership."
    }
    contention = {
      metric  = "OAuthLockTimeout", statistic = "Sum", period = 3600, threshold = 2
      message = "Repeated OAuth lock timeouts. Check concurrent invocations and Sony latency."
    }
    fallback = {
      metric  = "OAuthNpssoFallback", statistic = "Sum", period = 86400, threshold = 3
      message = "Frequent OAuth fallback to NPSSO. Investigate refresh token rotation."
    }
    expiry-7d = {
      metric  = "RefreshTokenRemainingSeconds", statistic = "Maximum", period = 3600, threshold = 604800
      message = "Refresh token expires within seven days. Check renewal and the backup NPSSO."
    }
    expiry-1d = {
      metric  = "RefreshTokenRemainingSeconds", statistic = "Maximum", period = 3600, threshold = 86400
      message = "Refresh token expires within one day. Verify the backup NPSSO and renewal."
    }
  }
}

resource "aws_cloudwatch_metric_alarm" "psn_oauth" {
  for_each            = local.oauth_alarms
  alarm_name          = "trophyquest-${var.environment}-psn-oauth-${each.key}"
  alarm_description   = each.value.message
  namespace           = "TrophyQuest/PSN"
  dimensions          = { Service = "psn-oauth" }
  metric_name         = each.value.metric
  statistic           = each.value.statistic
  period              = each.value.period
  evaluation_periods  = 1
  threshold           = each.value.threshold
  comparison_operator = startswith(each.key, "expiry-") ? "LessThanOrEqualToThreshold" : "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "ignore"
  alarm_actions       = [aws_sns_topic.psn_alerts.arn]
  ok_actions          = [aws_sns_topic.psn_alerts.arn]
}
