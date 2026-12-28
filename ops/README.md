# ops/ — one-time AWS setup for account 433449445863

These are bootstrap scripts run by a human in **AWS CloudShell** (signed in to
`433449445863`, region `af-south-1`). They are checked in so the infrastructure
is reproducible and the intent is reviewable — phase 2 replaces them with
Terraform.

| file | phase | what it does | run in |
|---|---|---|---|
| `phase0-aws.sh` | 0 | RDS automated backups (7 d), SNS alert topic, RDS CloudWatch alarms, monthly budget alarm | CloudShell, target account |
| `github-oidc.yaml` | 1 | GitHub OIDC provider + least-privilege `gha-vura-deploy` role + private `vura-deploy-artifacts-433449445863` bucket | CloudShell `aws cloudformation deploy` |

## Phase 0

```bash
bash ops/phase0-aws.sh
```

Then confirm both SNS subscription emails (the script prints which addresses).
Verify:

```bash
aws rds describe-db-instances --db-instance-identifier vura-prod --region af-south-1 \
  --query 'DBInstances[0].{BackupRetentionPeriod:BackupRetentionPeriod,BackupWindow:PreferredBackupWindow}'
aws cloudwatch describe-alarms --region af-south-1 --alarm-name-prefix vura-rds- \
  --query 'MetricAlarms[].[AlarmName,StateValue]' --output table
```

## Phase 1 — GitHub OIDC stack

```bash
aws cloudformation deploy \
  --region af-south-1 \
  --stack-name vura-github-oidc \
  --template-file ops/github-oidc.yaml \
  --capabilities CAPABILITY_NAMED_IAM \
  --parameter-overrides GitHubOrg=vuradeveloper GitHubRepo=vura-rider DeployBranch=admin-v2-reconciled

aws cloudformation describe-stacks --stack-name vura-github-oidc --region af-south-1 \
  --query 'Stacks[0].Outputs' --output table
```

Copy the `DeployRoleArn` output into GitHub → repo Settings → Secrets and
variables → Actions as a repository variable named `AWS_DEPLOY_ROLE_ARN`
(it is not a secret — ARNs are not credentials; only the short-lived OIDC token
is exchanged at runtime).

Note: if the account already has a `token.actions.githubusercontent.com` OIDC
provider, delete the `GitHubOidcProvider` resource from the template and
reference the existing one instead.
