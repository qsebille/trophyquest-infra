# The rotation script owns the SecureString. Never read its value into state.
locals {
  psn_npsso_parameter_name = "/trophyquest/psn/npsso"
}

resource "aws_iam_role_policy" "psn_npsso" {
  for_each = toset(["tq-lambda-psn-fetcher-role", "tq-lambda-psn-refresher-role"])

  name = "tq-psn-read-npsso"
  role = each.value
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "ssm:GetParameter"
      Resource = "arn:aws:ssm:${var.aws_region}:${data.aws_caller_identity.current.account_id}:parameter${local.psn_npsso_parameter_name}"
    }]
  })
}
