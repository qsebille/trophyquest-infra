# trophyquest-infra

Terraform configuration for TrophyQuest production. Run Terraform from
`terraform/envs/prod` with access to the existing S3 state backend.

## Image uploader Lambda

Terraform provisions `trophyquest-image-uploader` in `eu-west-3` with Python
3.12 on ARM64, a published version, the `prod` alias, and an enabled
EventBridge schedule running every 15 minutes. Each run processes up to
10 player avatars, 10 suite images, 100 trophy icons and 20 IGDB images.
The first apply also imports the existing execution role,
Scheduler role and CloudWatch log group. It replaces the two imported roles'
managed policy attachments with dedicated inline policies.

Build the bootstrap ZIP from the sibling `trophyquest-images` checkout using a
Python virtual environment with pip and the `zip` CLI:

```sh
cd ../trophyquest-images
bash scripts/package-lambda.sh 3.12 arm64
cd ../trophyquest-infra/terraform/envs/prod
terraform init
terraform validate
terraform plan -out=image-uploader.tfplan
```

The default ZIP path is `trophyquest-images/out/image-uploader.zip` in the
workspace. Override `image_uploader_zip_path` for a different checkout layout.
Keep a ZIP available for Terraform to evaluate the file hashes. Terraform
uploads it to `trophyquest-artifacts` under a content-addressed key at creation.
Later local builds and path changes leave the existing bootstrap object intact.
The GitHub
release workflow owns subsequent code updates and moves `prod` after a new
version is active. After a Terraform configuration change, promote the newly
published version explicitly before expecting that configuration on `prod`.

### Before the first invocation

For a fresh deployment only, set the schedule state to `DISABLED` before the
first apply and restore `ENABLED` after the checks below.

1. Apply the web service Liquibase image-cache changeset. Create a dedicated
   PostgreSQL login and grant access from a database administrator account.
   Supply the actual login with the `uploader_role` psql variable.

   ```sh
   psql --dbname="$TROPHYQUEST_DATABASE" --set=uploader_role=trophyquest_image_uploader \
     --file=image_uploader_postgres_grants.sql
   ```

2. Store a JSON secret value with `host`, `port`, `dbname`, `username` and
   `password` in the secret identified by the `image_uploader_postgres_secret_arn`
   output. Terraform manages the secret metadata and IAM policy. Use Secrets
   Manager directly to set the value.
3. Check that the PostgreSQL endpoint is reachable from a Lambda outside your
   VPC. If PostgreSQL requires private networking, configure the function's
   VPC access, private subnets, security group and outbound HTTPS before
   invoking it.
4. Set `AWS_ROLE_ARN` to `image_uploader_deploy_role_arn` and `AWS_REGION` to
   `eu-west-3` in the `trophyquest-images` GitHub deployment environment
   `prod`. Restrict deployment to `main`. Detach the legacy
   `tq-deploy-lambda-image-uploader-policy` from the shared
   `github-deploy-role` so the dedicated role handles uploader releases.
5. Invoke the `prod` alias manually with one nonzero limit of `1` and the
   other three limits set to `0`. Check the CloudWatch batch summary for one
   saved image and zero failures, the PostgreSQL URL and an HTTPS GET of the
   image. Keep the schedule disabled until the smoke test and a GitHub release
   have passed.

## IGDB backfill

Build the ZIP with `bash scripts/package-backfill.sh` from `trophyquest-igdb`.
Run `terraform plan` from `terraform/envs/prod`. Terraform owns the artifact,
published version and `prod` alias. The existing function, secrets, operator
role and Terraform addresses retain their screenshot-backfill names. For an
existing deployment, check that the plan retains those resources while
publishing the new package and handler.

Run `igdb_backfill_postgres_grants.sql` as a database administrator with
`psql --set=backfill_role=trophyquest_screenshot_backfill` to grant background
access and revoke the retired screenshot grants. For a new deployment, first
create the dedicated PostgreSQL login and populate its secret with `host`,
`port`, `dbname`, `username` and `password`. Populate the Twitch secret with
`client_id` and `client_secret`, or set `screenshot_backfill_twitch_secret_arn`
to reuse an existing secret. A reused secret encrypted with a customer-managed
KMS key also requires `kms:Decrypt` on that key.

Verify that the Lambda outside the VPC can reach PostgreSQL and make HTTPS
requests to Secrets Manager, Twitch and IGDB. Assume the role from
`screenshot_backfill_operator_role_arn` as `trophyquest-admin` to invoke the
alias manually.

1. Record the current `games_without_background` count in
   `metadata.catalog_statistics`. Check for whitespace-only
   `aws_background_url` values that mask an existing IGDB URL. If any exist,
   normalize those empty S3 values to SQL `NULL` so the API can serve the
   source and the uploader can queue it.
2. Preview a matched IGDB game with
   `{"operation":"backgrounds","game_ids":[1001]}`. Check the proposed URL and
   confirm `games_updated` is zero. Add `"dry_run":false` for the pilot write.
   Verify both the game and suite background before and after the image uploader
   copies the source to S3.
3. For a scan, use `{"operation":"backgrounds","mode":"scan","limit":50}`.
   Set `"dry_run":false` to apply the scan, beginning at the first page.
   Pass each returned `next_after_game_id` as `after_game_id` until it is null.
   For a failed invocation, retry the same payload.

## Player import

Apply the web service's `010-player-import` Liquibase migration, then grant
access to the production database roles from an administrator account:

```sh
psql --dbname="$TROPHYQUEST_DATABASE" --set=web_service_role="$WEB_SERVICE_DB_ROLE" \
  --set=psn_fetcher_role="$PSN_FETCHER_DB_ROLE" --file=player_import_postgres_grants.sql
```

The production EC2 role `tq-ec2-ssm-role` already has
`lambda:InvokeFunction` permission for `trophyquest-psn-fetcher:prod` through
`tq-ec2-inline-policy`. This deployment requires no Terraform apply.

Deploy `trophyquest-psn` before exposing the web service and frontend updates.
When targeting a different fetcher alias, set `PSN_FETCHER_FUNCTION` on the web
service and verify that the runtime role can invoke that alias. The fetcher
expects two asynchronous retry attempts, and the application allows up to
30 minutes for an import request.

## PSN Lambda access to Parameter Store

The PSN functions and their execution roles already exist outside this Terraform
configuration. `terraform/envs/prod/psn.tf` adds one inline policy to each of
`tq-lambda-psn-fetcher-role` and `tq-lambda-psn-refresher-role`. Each grants only
`ssm:GetParameter` on
`arn:aws:ssm:eu-west-3:<account-id>:parameter/trophyquest/psn/npsso`.
The Standard SecureString uses the AWS managed key `alias/aws/ssm`. No additional
KMS grant is needed with that key's default policy. The rotation operator
needs `ssm:PutParameter` on the same ARN. The deployment role needs neither grant.

Keep the value out of Terraform, including data sources, imports, tfvars,
outputs and plans. Only the script in the PSN repository writes the parameter.

Before migration, verify both execution roles and network configurations.
Run from the infrastructure repository with production credentials.

```bash
export AWS_REGION=eu-west-3 AWS_PAGER=""
aws sts get-caller-identity
for service in fetcher refresher; do
  for qualifier in '$LATEST' prod; do
    aws lambda get-function-configuration --function-name "trophyquest-psn-$service" \
      --qualifier "$qualifier" --query '[FunctionName,Version,Role,VpcConfig.VpcId,Runtime]' --output text
  done
done
cd terraform/envs/prod
terraform init
terraform fmt -check
terraform validate
terraform plan -out=psn.tfplan
```

Both functions were outside a customer VPC at migration review, with public
HTTPS access to the regional SSM endpoint. If that changes, check DNS, routing,
security groups, network ACLs and existing outbound HTTPS or an existing SSM
interface endpoint and its policy. PSN also requires outbound access. Stop
if connectivity is missing. Obtain approval before adding paid networking.

Review the plan for the two expected policy additions only. Keep the existing
image uploader bootstrap ZIP available as described above. After review run
`terraform apply psn.tfplan`. Allow IAM propagation before the PSN deployment.
Follow the **NPSSO migration and rollback** section of the `trophyquest-psn`
README to initialize the parameter, release, verify both aliases and clean up.
Keep both policies and the parameter while any SSM-based version may run,
including during rollback.

## PSN alerts (production)

Before planning from `terraform/envs/prod`, put the following setting in the
ignored `psn-alerts.auto.tfvars` file, replacing the example address, or set
`TF_VAR_psn_alert_email` in the deployment environment. This input is required
for all production plans. Do not put the address in the tracked terraform.tfvars.
Terraform marks it sensitive but the SNS endpoint remains in state.

```hcl
psn_alert_email = "ops@example.org"
```

Review the full production plan before applying. After deployment, the recipient
must confirm the SNS subscription by email. Verify its status in SNS and check
the Lambda EMF samples in CloudWatch under TrophyQuest/PSN (Service dimension).
SNS sends standard CloudWatch state changes to ALARM and OK. An initial OK
notification can occur when monitoring starts.

| Signal                                          | Trigger                                            | Response                                                                                                                       |
|-------------------------------------------------|----------------------------------------------------|--------------------------------------------------------------------------------------------------------------------------------|
| SsmFailure for each service                     | Any failure in one minute                          | Inspect Outcome, parameter presence and IAM/KMS access.                                                                        |
| PsnFailure for each service                     | Minimum of 1 in two hourly periods                 | Check PsnRejected, PsnUnavailable and PsnUnknown for the affected Service. Only investigate rotation for persistent rejection. |
| AWS/Lambda Errors for trophyquest-psn-refresher | At least one error in each of three hourly periods | Check logs for player failures, timeouts, database or authentication failures.                                                 |

The custom metrics use Service=psn-fetcher or psn-refresher. A successful
authentication in a period prevents that period from counting as all failed.
Lambda Errors includes retries and all versions. Authentication and Lambda
alarms can overlap. Missing data keeps the previous state when CloudWatch
cannot find enough real samples in its evaluation range. Sparse fetcher calls
may never produce two qualifying periods.

### NPSSO reminders and refresher inactivity

Deploy the age-emitting refresher and verify an hourly sample under
`TrophyQuest/PSN`, `NpssoAgeDays`, `Service=psn-refresher`, unit `None`.
Two independent alarms notify the same confirmed SNS subscription when the
hourly maximum reaches 45 and 55 days respectively. These are state changes,
not daily emails. Both may fire together if the first sample is already 55+.
Age counts whole days since the SSM parameter was written. Rewriting the same
cookie resets it. Neither threshold predicts Sony expiry or revocation.

Empty batches, failed SSM reads and unusable timestamps can omit age samples.
Missing data preserves the previous state, so silence cannot confirm rotation.
After running `scripts/update-npsso.sh`, check for a fresh low sample. An old
maximum can delay OK until a later hourly period below the threshold.

Keep the hourly schedule enabled. The inactivity alarm checks the sum of
`AWS/Lambda Invocations` for `trophyquest-psn-refresher` over 180 consecutive
one-minute periods. FILL substitutes zero for gaps and missing data also
counts as breaching. No recent history can trigger ALARM immediately on setup.
Delayed telemetry can cause a false alert. Check the schedule, permissions,
throttles and logs. Any reported invocation restores OK, including retries,
manual runs, empty batches and failures across all versions. Such calls can
mask a stopped schedule. OK does not guarantee fresh player data.

To check the alert resources without contacting AWS, run
`terraform test -filter=tests/psn_alerts.tftest.hcl` in the initialized production
directory. The mock plans intentionally target only the alert resources.

### PSN OAuth rollout

The production Terraform stack provisions one encrypted on-demand DynamoDB
table, two inline role policies restricted to GetItem/UpdateItem on the default
key and GetParameter on the rollout switch, five shared CloudWatch alarms
and the non-secret SSM parameter /trophyquest/psn/oauth-mode. The session
contents are never Terraform inputs. Never scan or print the table.

Review a fresh full plan and obtain explicit approval before applying.
The initial switch value is disabled. Terraform ignores subsequent operator
changes. After deploying both handlers through CI/CD, follow the application
README to progress through refresher and enabled, or return to disabled.
Changing the switch takes effect on the next active invocation.

Shared Service=psn-oauth alarms use the existing SNS topic for ALARM and OK.
Check store errors immediately, two lock timeouts per hour, three successful
NPSSO fallbacks per 24-hour period and remaining refresh lifetime below seven
days or one day. Missing samples preserve alarm state. No OAuth samples are
expected while disabled. Existing inactivity and NPSSO age alarms still apply.

## PSN CloudWatch dashboard

After applying the reviewed production plan, open CloudWatch → Dashboards →
Custom → `trophyquest-prod-psn`, or run `terraform output -raw psn_dashboard_url`
from `terraform/envs/prod`. Edit the dashboard in `psn_dashboard.tf` to keep
Terraform as the source of truth.

The default window is 24 hours with hourly buckets. Summary cards show the
latest available bucket, not daily totals. Counts include retries. Queue age
uses player update times, and NPSSO age measures time since the SSM write.
Missing samples do not imply success. The fetcher runs on demand and OAuth
charts can be empty when shared sessions are disabled. The alarm panel lists
existing alarms with active incidents first. No additional alerts are created.
