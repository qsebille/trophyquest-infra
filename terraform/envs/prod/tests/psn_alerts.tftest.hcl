mock_provider "aws" {
  mock_resource "aws_cloudwatch_metric_alarm" {
    override_during = plan
  }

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

run "should_remind_on_parameter_age_and_detect_inactivity" {
  command = plan
  plan_options {
    target = [
      aws_cloudwatch_metric_alarm.psn_npsso_age,
      aws_cloudwatch_metric_alarm.psn_refresh_inactive,
    ]
  }

  assert {
    condition = (
      keys(aws_cloudwatch_metric_alarm.psn_npsso_age) == ["45", "55"] &&
      alltrue([for days, alarm in aws_cloudwatch_metric_alarm.psn_npsso_age : (
        alarm.namespace == "TrophyQuest/PSN" && alarm.metric_name == "NpssoAgeDays" &&
        alarm.dimensions == tomap({ Service = "psn-refresher" }) && alarm.unit == "None" &&
        alarm.statistic == "Maximum" && alarm.period == 3600 && alarm.evaluation_periods == 1 &&
        alarm.threshold == tonumber(days) && alarm.comparison_operator == "GreaterThanOrEqualToThreshold" &&
        alarm.treat_missing_data == "ignore"
      )])
    )
    error_message = "Both age reminders must follow the refresher EMF contract and retain state across gaps."
  }

  assert {
    condition = alltrue([for alarm in [aws_cloudwatch_metric_alarm.psn_refresh_inactive] : (
      alarm.evaluation_periods == 180 && alarm.datapoints_to_alarm == 180 &&
      alarm.threshold == 1 && alarm.comparison_operator == "LessThanThreshold" &&
      alarm.treat_missing_data == "breaching" && length(alarm.metric_query) == 2 &&
      anytrue([for q in alarm.metric_query : q.id == "activity" && q.return_data && q.expression == "FILL(invocations, 0)"]) &&
      anytrue([for q in alarm.metric_query : q.id == "invocations" && !q.return_data && length(q.metric) == 1 &&
        alltrue([for m in q.metric : m.namespace == "AWS/Lambda" && m.metric_name == "Invocations" &&
          m.dimensions == tomap({ FunctionName = "trophyquest-psn-refresher" }) && m.period == 60 && m.stat == "Sum"
        ])
      ])
    )])
    error_message = "Require 180 consecutive minutes without a refresher invocation."
  }

  assert {
    condition = alltrue([for alarm in concat(values(aws_cloudwatch_metric_alarm.psn_npsso_age), [aws_cloudwatch_metric_alarm.psn_refresh_inactive]) : (
      contains(alarm.alarm_actions, aws_sns_topic.psn_alerts.arn) &&
      contains(alarm.ok_actions, aws_sns_topic.psn_alerts.arn)
    )])
    error_message = "Route all reminders, inactivity and recovery notifications to the existing PSN topic."
  }
}

run "should_start_oauth_disabled_and_route_shared_session_alarms" {
  command = plan
  plan_options {
    target = [aws_iam_role_policy.psn_oauth, aws_cloudwatch_metric_alarm.psn_oauth]
  }

  assert {
    condition = (
      aws_ssm_parameter.psn_oauth_mode.value == "disabled" &&
      aws_dynamodb_table.psn_oauth.billing_mode == "PAY_PER_REQUEST" &&
      aws_dynamodb_table.psn_oauth.hash_key == "sessionId" &&
      length(aws_iam_role_policy.psn_oauth) == 2 &&
      length(aws_cloudwatch_metric_alarm.psn_oauth) == 5 &&
      alltrue([for alarm in aws_cloudwatch_metric_alarm.psn_oauth :
        alarm.dimensions["Service"] == "psn-oauth" &&
        contains(alarm.alarm_actions, aws_sns_topic.psn_alerts.arn) &&
        contains(alarm.ok_actions, aws_sns_topic.psn_alerts.arn)
      ])
    )
    error_message = "Provision a disabled shared session with alert and recovery notifications."
  }
}

run "should_build_psn_dashboard" {
  command = plan
  plan_options {
    target = [aws_cloudwatch_dashboard.psn]
  }

  override_resource {
    target          = aws_cloudwatch_metric_alarm.psn_refresh_errors
    override_during = plan
    values          = { arn = "arn:aws:cloudwatch:eu-west-3:123456789012:alarm:refresher-errors" }
  }

  assert {
    condition = (
      length(jsondecode(aws_cloudwatch_dashboard.psn.dashboard_body).widgets[4].properties.alarms) == 13 &&
      contains(jsondecode(aws_cloudwatch_dashboard.psn.dashboard_body).widgets[4].properties.alarms, aws_cloudwatch_metric_alarm.psn_refresh_errors.arn)
    )
    error_message = "Include all PSN and OAuth alarms in the status widget."
  }

  assert {
    condition = alltrue([for w in jsondecode(aws_cloudwatch_dashboard.psn.dashboard_body).widgets :
      w.x + w.width <= 24 && (w.type == "alarm" || try(w.properties.region == var.aws_region && w.properties.period == 3600, false))
    ])
    error_message = "Use hourly regional metrics and stay within the CloudWatch grid."
  }
}
