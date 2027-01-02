#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# Vura phase 0 hardening for account 433449445863 (run in AWS CloudShell).
#
#   bash ops/phase0-aws.sh
#
# Idempotent. Does:
#   1. RDS automated backups: retention 7 days (point-in-time recovery)
#   2. SNS topic vura-prod-alerts + email subscriptions
#   3. CloudWatch alarms on RDS: CPU, free storage, connections, disk queue
#   4. AWS Budgets alarm (monthly, default $25, 80% actual + 100% forecasted)
#
# Not covered here (phase 1): EB log streaming to CloudWatch, environment-health
# alarm, staging environment, GitHub OIDC deploy role (ops/github-oidc.yaml).
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail
export AWS_REGION=af-south-1

ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
[ "$ACCOUNT" = "433449445863" ] || { echo "WRONG ACCOUNT: $ACCOUNT (expected 433449445863)"; exit 1; }

# Resolve the production DB automatically: the instance the live EB environment
# points at (DB_HOST), falling back to `vura-prod` or the account's only DB.
DB_ID="${DB_ID:-}"
if [ -z "$DB_ID" ] || ! aws rds describe-db-instances --db-instance-identifier "$DB_ID" \
    --region af-south-1 >/dev/null 2>&1; then
  EB_HOST=$(aws elasticbeanstalk describe-configuration-settings \
    --application-name vura-rider --environment-name vura-rider-prod --region af-south-1 \
    --query "ConfigurationSettings[0].OptionSettings[?OptionName=='DB_HOST'].Value | [0]" \
    --output text 2>/dev/null || true)
  echo "EB DB_HOST: ${EB_HOST:-unknown}"
  echo "RDS instances: $(aws rds describe-db-instances --region af-south-1 \
    --query 'DBInstances[].[DBInstanceIdentifier,Endpoint.Address,DBInstanceStatus]' --output table 2>/dev/null || echo none)"
  if [ -n "$EB_HOST" ] && [ "$EB_HOST" != "None" ]; then
    DB_ID=$(aws rds describe-db-instances --region af-south-1 \
      --query "DBInstances[?Endpoint.Address=='${EB_HOST}'].DBInstanceIdentifier | [0]" --output text 2>/dev/null || true)
  fi
  if [ -z "$DB_ID" ] || [ "$DB_ID" = "None" ]; then
    COUNT=$(aws rds describe-db-instances --region af-south-1 --query 'length(DBInstances)' --output text 2>/dev/null || echo 0)
    if [ "$COUNT" = "1" ]; then
      DB_ID=$(aws rds describe-db-instances --region af-south-1 \
        --query 'DBInstances[0].DBInstanceIdentifier' --output text)
    fi
  fi
  if [ -z "$DB_ID" ] || [ "$DB_ID" = "None" ]; then
    echo "ERROR: no RDS instance matches the EB DB_HOST ($EB_HOST) in this account/region."
    echo "Paste the table above — do not guess an instance identifier."
    exit 1
  fi
fi
echo "using DB_ID=$DB_ID"
TOPIC_NAME=vura-prod-alerts
ALERT_EMAILS="${ALERT_EMAILS:-ridevura@gmail.com info@ridevura.com}"
BUDGET_USD="${BUDGET_USD:-25}"
BUDGET_EMAIL="${BUDGET_EMAIL:-ridevura@gmail.com}"

echo "== 1. RDS automated backups =="
RET=$(aws rds describe-db-instances --db-instance-identifier "$DB_ID" \
  --region af-south-1 --query 'DBInstances[0].BackupRetentionPeriod' --output text)
echo "current retention: ${RET} day(s)"
if [ "$RET" -lt 7 ] 2>/dev/null; then
  if aws rds modify-db-instance --db-instance-identifier "$DB_ID" \
      --backup-retention-period 7 \
      --preferred-backup-window 02:00-03:00 \
      --apply-immediately --region af-south-1 >/dev/null 2>/tmp/reterr; then
    aws rds wait db-instance-available --db-instance-identifier "$DB_ID" --region af-south-1
  else
    cat /tmp/reterr
    echo "7 days rejected (free plan) — using the maximum allowed (1 day)"
    if [ "$RET" -lt 1 ] 2>/dev/null; then
      aws rds modify-db-instance --db-instance-identifier "$DB_ID" \
        --backup-retention-period 1 --apply-immediately --region af-south-1 >/dev/null
      aws rds wait db-instance-available --db-instance-identifier "$DB_ID" --region af-south-1
    fi
  fi
fi
echo "retention now: $(aws rds describe-db-instances --db-instance-identifier "$DB_ID" \
  --region af-south-1 --query 'DBInstances[0].BackupRetentionPeriod' --output text) day(s)"

echo "== 2. SNS alerts topic =="
TOPIC_ARN=$(aws sns create-topic --name "$TOPIC_NAME" --region af-south-1 --query TopicArn --output text)
echo "topic: $TOPIC_ARN"
for ADDR in $ALERT_EMAILS; do
  SUB_ARN=$(aws sns subscribe --topic-arn "$TOPIC_ARN" --protocol email \
    --notification-endpoint "$ADDR" --region af-south-1 --query SubscriptionArn --output text || true)
  echo "  subscribe $ADDR -> $SUB_ARN (confirm the email link once)"
done

echo "== 3. CloudWatch alarms (RDS) =="
alarm() {
  local NAME="$1" METRIC="$2" OP="$3" THRESHOLD="$4" PERIODS="$5" STAT="${6:-Average}" DESC="$7"
  aws cloudwatch put-metric-alarm --region af-south-1 \
    --alarm-name "vura-rds-${NAME}" \
    --alarm-description "$DESC" \
    --namespace AWS/RDS --metric-name "$METRIC" \
    --dimensions Name=DBInstanceIdentifier,Value="$DB_ID" \
    --statistic "$STAT" --period 300 --evaluation-periods "$PERIODS" \
    --threshold "$THRESHOLD" --comparison-operator "$OP" \
    --treat-missing-data notBreaching \
    --alarm-actions "$TOPIC_ARN" --ok-actions "$TOPIC_ARN" >/dev/null
  echo "  alarm vura-rds-${NAME}: ${METRIC} ${OP} ${THRESHOLD} (${PERIODS} x 5m) -> SNS"
}
alarm "cpu-high"        CPUUtilization          GreaterThanThreshold 80          3 Average "RDS vura-prod CPU above 80% for 15 min"
alarm "storage-low"     FreeStorageSpace        LessThanThreshold    3000000000  2 Average "RDS vura-prod free storage below 3 GB"
alarm "storage-critical" FreeStorageSpace       LessThanThreshold    1000000000  1 Average "RDS vura-prod free storage below 1 GB — act now"
alarm "connections-high" DatabaseConnections    GreaterThanThreshold 80          2 Average "RDS vura-prod connections above 80 for 10 min"
alarm "disk-queue-high" DiskQueueDepth          GreaterThanThreshold 10          3 Average "RDS vura-prod disk queue above 10 for 15 min"

echo "== 4. AWS Budgets alarm =="
cat > /tmp/vura-budget.json <<JSON
{
  "BudgetName": "vura-monthly",
  "BudgetLimit": {"Amount": "${BUDGET_USD}", "Unit": "USD"},
  "TimeUnit": "MONTHLY",
  "BudgetType": "COST"
}
JSON
cat > /tmp/vura-budget-notify.json <<JSON
[
  {
    "Notification": {"NotificationType": "ACTUAL", "ComparisonOperator": "GREATER_THAN", "Threshold": 80, "ThresholdType": "PERCENTAGE"},
    "Subscribers": [{"SubscriptionType": "EMAIL", "Address": "${BUDGET_EMAIL}"}]
  },
  {
    "Notification": {"NotificationType": "FORECASTED", "ComparisonOperator": "GREATER_THAN", "Threshold": 100, "ThresholdType": "PERCENTAGE"},
    "Subscribers": [{"SubscriptionType": "EMAIL", "Address": "${BUDGET_EMAIL}"}]
  }
]
JSON
# Budgets is a global API reached through us-east-1.
aws budgets create-budget --region us-east-1 --account-id "$ACCOUNT" \
  --budget file:///tmp/vura-budget.json \
  --notifications-with-subscribers file:///tmp/vura-budget-notify.json >/dev/null 2>&1 \
  && echo "  budget vura-monthly created (\$${BUDGET_USD}/month)" \
  || echo "  budget vura-monthly already exists or failed — check: aws budgets describe-budgets --account-id $ACCOUNT --region us-east-1"

echo
echo "== summary =="
aws cloudwatch describe-alarms --region af-south-1 \
  --alarm-name-prefix vura-rds- \
  --query 'MetricAlarms[].[AlarmName,StateValue,MetricName,Threshold]' --output table
echo "DONE — confirm the SNS email subscriptions and keep ALB/EC2/EBS costs in mind for the budget."
