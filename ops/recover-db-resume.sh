#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# Vura — resume the DB recovery after the interrupted run.
#
# State when this is needed: vura-prod exists (available), the dump was
# restored and the manual snapshot was taken, but Elastic Beanstalk was never
# repointed at the NEW master password -> env is Red, /api/share returns 500.
#
# Run in CloudShell, account 433449445863:
#     bash ops/recover-db-resume.sh
#
# Steps:
#   1. print recent EB events
#   2. verify the restored DB via a temporary SSM VM (counts, bucket column,
#      migrations recorded) — aborts if the restore is not there
#   3. update EB DB_HOST + DB_PASSWORD (triggers a deployment)
#   4. wait for Ready/Green, print events/health if it does not get there
#   5. probe a DB-backed public route (404 = DB reachable)
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail
export AWS_REGION=af-south-1

ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
[ "$ACCOUNT" = "433449445863" ] || { echo "WRONG ACCOUNT: $ACCOUNT"; exit 1; }

DB_ID=vura-prod
APP=vura-rider
ENVNAME=vura-rider-prod
BUCKET=vura-driver-docs-433449445863
PASS_FILE="$HOME/vura-new-db-password.txt"
REMOTE_OUT=/tmp/resume-remote-out.txt

[ -s "$PASS_FILE" ] || { echo "ERROR: missing $PASS_FILE"; exit 1; }
DB_PASS=$(tr -d '[:space:]' < "$PASS_FILE")
DB_HOST=$(aws rds describe-db-instances --db-instance-identifier "$DB_ID" --region af-south-1 \
  --query 'DBInstances[0].Endpoint.Address' --output text)
echo "DB_HOST=$DB_HOST"
echo "RDS: $(aws rds describe-db-instances --db-instance-identifier "$DB_ID" --region af-south-1 \
  --query 'DBInstances[0].[DBInstanceStatus,BackupRetentionPeriod,DeletionProtection]' --output text)"

echo "== 1. recent EB events =="
aws elasticbeanstalk describe-events --environment-name "$ENVNAME" --region af-south-1 \
  --max-items 8 --query 'Events[].[EventDate,Severity,Message]' --output text | cut -c1-200 || true

echo "== 2. verify the restored DB =="
VPC=$(aws ec2 describe-vpcs --region af-south-1 --filters Name=isDefault,Values=true --query 'Vpcs[0].VpcId' --output text)
VPC_CIDR=$(aws ec2 describe-vpcs --vpc-ids "$VPC" --region af-south-1 --query 'Vpcs[0].CidrBlock' --output text)
RDS_SG=$(aws ec2 describe-security-groups --region af-south-1 --filters Name=group-name,Values=vura-rds-sg \
  --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || true)
[ -n "$RDS_SG" ] && [ "$RDS_SG" != "None" ] && \
  aws ec2 authorize-security-group-ingress --group-id "$RDS_SG" --protocol tcp --port 5432 \
    --cidr "$VPC_CIDR" --region af-south-1 >/dev/null 2>&1 || true
aws ec2 authorize-security-group-ingress --group-id "$RDS_SG" --protocol tcp --port 5432 \
  --source-group sg-0858ddf7bfd82e260 --region af-south-1 >/dev/null 2>&1 || true

aws ssm put-parameter --name /vura/db-password --type SecureString --value "$DB_PASS" \
  --overwrite --region af-south-1 >/dev/null

cat > /tmp/vura-restore-trust.json <<'JSON'
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}
JSON
aws iam get-role --role-name vura-restore-role >/dev/null 2>&1 || \
  aws iam create-role --role-name vura-restore-role --assume-role-policy-document file:///tmp/vura-restore-trust.json >/dev/null
aws iam attach-role-policy --role-name vura-restore-role \
  --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore >/dev/null 2>&1 || true
cat > /tmp/vura-restore-policy.json <<JSON
{"Version":"2012-10-17","Statement":[
  {"Effect":"Allow","Action":["s3:GetObject","s3:ListBucket"],
   "Resource":["arn:aws:s3:::${BUCKET}","arn:aws:s3:::${BUCKET}/*"]},
  {"Effect":"Allow","Action":["ssm:GetParameter"],
   "Resource":"arn:aws:ssm:af-south-1:${ACCOUNT}:parameter/vura/*"}
]}
JSON
aws iam put-role-policy --role-name vura-restore-role --policy-name VuraRestore \
  --policy-document file:///tmp/vura-restore-policy.json
aws iam get-instance-profile --instance-profile-name vura-restore-profile >/dev/null 2>&1 || \
  aws iam create-instance-profile --instance-profile-name vura-restore-profile >/dev/null
aws iam add-role-to-instance-profile --instance-profile-name vura-restore-profile \
  --role-name vura-restore-role >/dev/null 2>&1 || true
for i in $(seq 1 24); do
  R=$(aws iam get-instance-profile --instance-profile-name vura-restore-profile \
    --query 'InstanceProfile.Roles[0].RoleName' --output text 2>/dev/null || true)
  [ "$R" = "vura-restore-role" ] && break; sleep 5
done

VM_SG=$(aws ec2 describe-security-groups --region af-south-1 --filters Name=group-name,Values=vura-restore-sg \
  --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || true)
if [ -z "$VM_SG" ] || [ "$VM_SG" = "None" ]; then
  VM_SG=$(aws ec2 create-security-group --group-name vura-restore-sg --description "Vura DB check" \
    --vpc-id "$VPC" --region af-south-1 --query GroupId --output text)
fi
SUBNET=$(aws ec2 describe-subnets --filters Name=vpc-id,Values=$VPC --region af-south-1 --query 'Subnets[0].SubnetId' --output text)
AMI=$(aws ssm get-parameters --names /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 \
  --region af-south-1 --query 'Parameters[0].Value' --output text)

INSTANCE_ID=$(aws ec2 run-instances --image-id "$AMI" --instance-type t3.micro \
  --subnet-id "$SUBNET" --security-group-ids "$VM_SG" \
  --iam-instance-profile Name=vura-restore-profile --associate-public-ip-address \
  --region af-south-1 --tag-specifications 'ResourceType=instance,Tags=[{Key=Name,Value=vura-check-vm}]' \
  --query 'Instances[0].InstanceId' --output text)
echo "INSTANCE_ID=$INSTANCE_ID"

PING=""
for i in $(seq 1 40); do
  PING=$(aws ssm describe-instance-information --region af-south-1 \
    --filters Key=InstanceIds,Values="$INSTANCE_ID" \
    --query 'InstanceInformationList[0].PingStatus' --output text 2>/dev/null || true)
  [ "$PING" = "Online" ] && break; sleep 10
done
[ "$PING" = "Online" ] || { echo "ERROR: SSM never online"; exit 1; }

cat > /tmp/resume-remote.sh <<'REMOTE'
#!/bin/bash
set -eu
export AWS_REGION=af-south-1
HOST=__HOST__
sudo dnf install -y postgresql17 >/dev/null 2>&1 || true
command -v psql >/dev/null 2>&1 || {
  sudo dnf install -y "https://download.postgresql.org/pub/repos/yum/reporpms/EL-9-x86_64/pgdg-redhat-repo-latest.noarch.rpm" >/dev/null
  sudo dnf install -y postgresql17 >/dev/null
}
export PGPASSWORD=$(aws ssm get-parameter --name /vura/db-password --with-decryption \
  --region af-south-1 --query Parameter.Value --output text)
Q() { psql -h "$HOST" -U vura_admin -d vura -Atc "$1"; }
echo "public_tables=$(Q "select count(*) from pg_tables where schemaname='public'")"
for t in users driver_profiles driver_documents rides payments; do
  c=$(Q "select count(*) from $t" 2>/dev/null || echo MISSING)
  s=$(Q "select md5(coalesce(string_agg(id::text, ',' order by id::text),'')) from $t" 2>/dev/null || echo NA)
  echo "$t count=$c sig=$s"
done
echo "docs_bucket=$(Q "select coalesce(s3_bucket,'?') from driver_documents limit 1")"
echo "mig_024=$(Q "select count(*) from schema_migrations where filename='024_driver_break.sql'")"
echo "mig_025=$(Q "select count(*) from schema_migrations where filename='025_vehicle_review.sql'")"
echo "mig_026=$(Q "select count(*) from schema_migrations where filename='026_duplicate_accounts.sql'")"
echo "RESUME_CHECK_DONE"
REMOTE

sed -i "s|__HOST__|${DB_HOST}|" /tmp/resume-remote.sh
B64=$(base64 -w0 < /tmp/resume-remote.sh)
CMD_ID=$(aws ssm send-command --instance-ids "$INSTANCE_ID" \
  --document-name AWS-RunShellScript \
  --parameters commands="echo ${B64} | base64 -d > /tmp/r.sh; bash /tmp/r.sh" \
  --region af-south-1 --query 'Command.CommandId' --output text)
S=""
for i in $(seq 1 60); do
  S=$(aws ssm get-command-invocation --command-id "$CMD_ID" --instance-id "$INSTANCE_ID" \
    --region af-south-1 --query Status --output text 2>/dev/null || true)
  case "$S" in Success|Failed|Cancelled|TimedOut) break ;; esac
  sleep 10
done
aws ssm get-command-invocation --command-id "$CMD_ID" --instance-id "$INSTANCE_ID" \
  --region af-south-1 --query '{Status:Status,Out:StandardOutputContent,Err:StandardErrorContent}' --output json \
  | tee /tmp/resume-invocation.json
python3 - <<'PY' > "$REMOTE_OUT"
import json
d = json.load(open('/tmp/resume-invocation.json'))
print(d.get('Out') or '')
PY
aws ec2 terminate-instances --instance-ids "$INSTANCE_ID" --region af-south-1 >/dev/null
echo "VM_TERMINATED"

if ! grep -q 'users count=[1-9]' "$REMOTE_OUT"; then
  echo "ABORT: the restored DB has no users — dump restore did not complete. Nothing changed on EB."
  exit 1
fi
echo "DB check OK — proceeding to repoint EB"

echo "== 3. EB: DB_HOST + DB_PASSWORD =="
aws elasticbeanstalk update-environment --application-name "$APP" --environment-name "$ENVNAME" \
  --region af-south-1 \
  --option-settings \
    Namespace=aws:elasticbeanstalk:application:environment,OptionName=DB_HOST,Value="$DB_HOST" \
    Namespace=aws:elasticbeanstalk:application:environment,OptionName=DB_PASSWORD,Value="$DB_PASS" >/dev/null

echo "waiting for Ready/Green (deployment ~3-6 min)..."
for i in $(seq 1 80); do
  LINE=$(aws elasticbeanstalk describe-environments --application-name "$APP" \
    --environment-names "$ENVNAME" --region af-south-1 \
    --query 'Environments[0].[Status,Health]' --output text 2>/dev/null || true)
  [ $((i % 4)) -eq 1 ] && echo "[$i] $LINE"
  if echo "$LINE" | grep -q '^Ready[[:space:]]*Green'; then echo "ENV: $LINE"; break; fi
  sleep 15
done

echo "== 4. status =="
aws elasticbeanstalk describe-environments --application-name "$APP" --environment-names "$ENVNAME" \
  --region af-south-1 --query 'Environments[0].{Status:Status,Health:Health,Version:VersionLabel}' --output table
aws elasticbeanstalk describe-environment-health --environment-name "$ENVNAME" --attribute-names All \
  --region af-south-1 --query '{Status:Status,Color:Color,Causes:Causes}' --output json || true
echo "--- last events ---"
aws elasticbeanstalk describe-events --environment-name "$ENVNAME" --region af-south-1 \
  --max-items 10 --query 'Events[].[EventDate,Severity,Message]' --output text | cut -c1-200 || true

echo "== 5. public DB probe =="
CODE=$(curl -s -o /tmp/share.out -w '%{http_code}' https://api.ridevura.com/api/share/not-a-real-token || true)
echo "GET /api/share/<bogus> -> HTTP $CODE (expect 404)"
cat /tmp/share.out; echo
echo "RECOVERY_RESUME_DONE"
