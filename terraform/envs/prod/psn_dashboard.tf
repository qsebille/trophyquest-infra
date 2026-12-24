locals {
  psn_dashboard_alarms = concat(
    [aws_cloudwatch_metric_alarm.psn_refresh_errors.arn, aws_cloudwatch_metric_alarm.psn_refresh_inactive.arn],
    [for alarm in aws_cloudwatch_metric_alarm.psn_auth : alarm.arn],
    [for alarm in aws_cloudwatch_metric_alarm.psn_ssm : alarm.arn],
    [for alarm in aws_cloudwatch_metric_alarm.psn_npsso_age : alarm.arn],
    [for alarm in aws_cloudwatch_metric_alarm.psn_oauth : alarm.arn],
  )

  psn_summary = [
    { title = "NPSSO age (days)", metric = "NpssoAgeDays", stat = "Maximum" },
    { title = "Players refreshed", metric = "PlayersRefreshed", stat = "Sum" },
    { title = "Players failed", metric = "PlayersFailed", stat = "Sum" },
    { title = "Oldest eligible player (seconds)", metric = "OldestEligiblePlayerAgeSeconds", stat = "Maximum" },
  ]

  psn_charts = [
    {
      title = "Player activity"
      metrics = [for name in ["PlayersSelected", "PlayersRefreshed", "PlayersSkipped", "PlayersFailed", "EmptyBatch"] :
      ["TrophyQuest/PSN", name, "Service", "psn-refresher"]]
    },
    {
      title = "Oldest eligible player (hours)"
      metrics = [
        ["TrophyQuest/PSN", "OldestEligiblePlayerAgeSeconds", "Service", "psn-refresher", { id = "age", stat = "Maximum", visible = false }],
        [{ expression = "age / 3600", label = "Queue age (h)" }],
      ]
    },
    {
      title = "Reconciliations"
      metrics = [for name in ["ReconciliationsSucceeded", "ReconciliationsSkipped", "ReconciliationsFailed"] :
      ["TrophyQuest/PSN", name, "Service", "psn-refresher"]]
    },
    {
      title = "Refresher executions"
      metrics = [for name in ["Invocations", "Errors", "Throttles"] :
      ["AWS/Lambda", name, "FunctionName", "trophyquest-psn-refresher"]]
    },
    {
      title = "Refresher authentication failures"
      metrics = [for name in ["SsmFailure", "PsnRejected", "PsnUnavailable", "PsnUnknown"] :
      ["TrophyQuest/PSN", name, "Service", "psn-refresher"]]
    },
    {
      title = "Fetcher authentication failures (on demand)"
      metrics = [for name in ["SsmFailure", "PsnRejected", "PsnUnavailable", "PsnUnknown"] :
      ["TrophyQuest/PSN", name, "Service", "psn-fetcher"]]
    },
    {
      title = "OAuth events"
      metrics = [for name in ["OAuthStoreFailure", "OAuthLockTimeout", "OAuthNpssoFallback"] :
      ["TrophyQuest/PSN", name, "Service", "psn-oauth"]]
    },
    {
      title = "Refresh token remaining (days)"
      metrics = [
        ["TrophyQuest/PSN", "RefreshTokenRemainingSeconds", "Service", "psn-oauth", { id = "ttl", stat = "Maximum", visible = false }],
        [{ expression = "ttl / 86400", label = "Remaining days" }],
      ]
    },
    {
      title = "Lambda peak duration (ms)"
      metrics = [for service in local.psn_services :
      ["AWS/Lambda", "Duration", "FunctionName", "trophyquest-${service}", { stat = "Maximum", label = service }]]
    },
    {
      title   = "NPSSO age (days since SSM update)"
      metrics = [["TrophyQuest/PSN", "NpssoAgeDays", "Service", "psn-refresher", { stat = "Maximum" }]]
    },
  ]
}

resource "aws_cloudwatch_dashboard" "psn" {
  dashboard_name = "trophyquest-${var.environment}-psn"
  dashboard_body = jsonencode({
    start          = "-PT24H"
    periodOverride = "inherit"
    widgets = concat(
      [for i, item in local.psn_summary : {
        type = "metric", x = i * 6, y = 0, width = 6, height = 4
        properties = {
          region  = var.aws_region, view = "singleValue", period = 3600
          title   = item.title, stat = item.stat, sparkline = true
          metrics = [["TrophyQuest/PSN", item.metric, "Service", "psn-refresher"]]
        }
      }],
      [{
        type = "alarm", x = 0, y = 4, width = 24, height = 5
        properties = {
          title = "PSN alarms", alarms = local.psn_dashboard_alarms, sortBy = "stateUpdatedTimestamp"
        }
      }],
      [for i, chart in local.psn_charts : {
        type = "metric", x = (i % 2) * 12, y = 9 + floor(i / 2) * 6, width = 12, height = 6
        properties = {
          region = var.aws_region, view = "timeSeries", period = 3600, stat = "Sum"
          title  = chart.title, metrics = chart.metrics
        }
      }],
    )
  })
}

output "psn_dashboard_url" {
  value = "https://${var.aws_region}.console.aws.amazon.com/cloudwatch/home?region=${var.aws_region}#dashboards:name=${aws_cloudwatch_dashboard.psn.dashboard_name}"
}
