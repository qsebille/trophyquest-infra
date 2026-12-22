mock_provider "aws" {
  mock_resource "aws_sns_topic" {
    override_during = plan
    defaults = {
      arn = "arn:aws:sns:eu-west-3:123456789012:trophyquest-prod-psn-alerts"
    }
  }
}

mock_provider "aws" {
  alias = "us_east_1"
}

variables {
  psn_alert_email = "ops@example.org"
}

run "should_reject_invalid_email" {
  command = plan
  variables {
    psn_alert_email = "invalid"
  }
  plan_options {
    target = [aws_sns_topic_subscription.psn_email]
  }
  expect_failures = [var.psn_alert_email]
}

run "should_route_psn_failures_and_recoveries" {
  command = plan
  plan_options {
    target = [
      aws_sns_topic_subscription.psn_email,
      aws_cloudwatch_metric_alarm.psn_ssm,
      aws_cloudwatch_metric_alarm.psn_auth,
      aws_cloudwatch_metric_alarm.psn_refresh_errors,
    ]
  }

  assert {
    condition = (
      aws_sns_topic_subscription.psn_email.protocol == "email" &&
      aws_sns_topic_subscription.psn_email.endpoint == var.psn_alert_email &&
      aws_sns_topic_subscription.psn_email.topic_arn == aws_sns_topic.psn_alerts.arn
    )
    error_message = "The configured email must subscribe to the alert topic."
  }

  assert {
    condition = alltrue([for service in ["psn-fetcher", "psn-refresher"] : (
      aws_cloudwatch_metric_alarm.psn_ssm[service].dimensions.Service == service &&
      aws_cloudwatch_metric_alarm.psn_ssm[service].metric_name == "SsmFailure" &&
      aws_cloudwatch_metric_alarm.psn_ssm[service].statistic == "Maximum" &&
      aws_cloudwatch_metric_alarm.psn_ssm[service].evaluation_periods == 1 &&
      aws_cloudwatch_metric_alarm.psn_auth[service].dimensions.Service == service &&
      aws_cloudwatch_metric_alarm.psn_auth[service].metric_name == "PsnFailure" &&
      aws_cloudwatch_metric_alarm.psn_auth[service].statistic == "Minimum" &&
      aws_cloudwatch_metric_alarm.psn_auth[service].period == 3600 &&
      aws_cloudwatch_metric_alarm.psn_auth[service].evaluation_periods == 2 &&
      aws_cloudwatch_metric_alarm.psn_auth[service].datapoints_to_alarm == 2
    )])
    error_message = "Check per-service metrics and thresholds against the EMF contract."
  }

  assert {
    condition = (
      aws_cloudwatch_metric_alarm.psn_refresh_errors.dimensions.FunctionName == "trophyquest-psn-refresher" &&
      aws_cloudwatch_metric_alarm.psn_refresh_errors.metric_name == "Errors" &&
      aws_cloudwatch_metric_alarm.psn_refresh_errors.evaluation_periods == 3 &&
      aws_cloudwatch_metric_alarm.psn_refresh_errors.period == 3600
    )
    error_message = "Monitor three hours of refresher errors."
  }

  assert {
    condition = alltrue([for alarm in concat(values(aws_cloudwatch_metric_alarm.psn_ssm), values(aws_cloudwatch_metric_alarm.psn_auth), [aws_cloudwatch_metric_alarm.psn_refresh_errors]) : (
      alarm.treat_missing_data == "ignore" &&
      alarm.threshold == 1 &&
      contains(alarm.alarm_actions, aws_sns_topic.psn_alerts.arn) &&
      contains(alarm.ok_actions, aws_sns_topic.psn_alerts.arn)
    )])
    error_message = "Every alarm must preserve state on missing data and notify on failure and recovery."
  }
}
