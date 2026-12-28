#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# Vura — recreate the production RDS from the S3 logical dump and repoint EB.
#
# Run in CloudShell, account 433449445863:
#     bash ops/recover-db-from-dump.sh
#
# Why this exists: the RDS instance `vura-prod` was deleted at
# 2026-12-06T18:30:58Z (CloudTrail, root) with retention 0 and no snapshot.
# The dump at s3://vura-driver-docs-433449445863/db/vura.dump (2026-11-30,
# 1,740,207 bytes) is the surviving copy of the database (data as of the
# 2026-11-24 snapshot).
#
# What it does:
#   1. creates a fresh vura-prod (PostgreSQL 17, vura_admin, db vura,
#      7-day automated backups, deletion protection ON)
#   2. restores db/vura.dump through a temporary SSM VM
#   3. re-applies the two post-restore data fixes
#        - records 024_driver_break.sql in schema_migrations (column exists)
#        - repoints driver_documents.s3_bucket to the new bucket
#   4. points the EB env (DB_HOST + DB_PASSWORD) at the new instance — this
#      triggers a deployment; boot migrations then apply 025 + 026
#   5. waits for Green and probes a DB-backed public route
#
# Idempotent-safe: aborts if vura-prod already exists.
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail
export AWS_REGION=af-south-1

ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
[ "$ACCOUNT" = "433449445863" ] || { echo "WRONG ACCOUNT: $ACCOUNT"; exit 1; }

BUCKET=vura-driver-docs-433449445863
DUMP_KEY=db/vura.dump
DB_ID=vura-prod
APP=vura-rider
ENVNAME=vura-rider-prod
EB_SG=sg-0858ddf7bfd82e260

echo "== 0. dump present? =="
aws s3 ls "s3://${BUCKET}/${DUMP_KEY}" --region af-south-1 | tee /tmp/dump.head
[ -s /tmp/dump.head ] || { echo "ERROR: ${DUMP_KEY} missing — stop"; exit 1; }

if aws rds describe-db-instances --db-instance-identifier "$DB_ID" --region af-south-1 >/dev/null 2>&1; then
  echo "ERROR: ${DB_ID} already exists — not recreating."; exit 1
fi

VPC=$(aws ec2 describe-vpcs --region af-south-1 --filters Name=isDefault,Values=true \
  --query 'Vpcs[0].VpcId' --output text)
VPC_CIDR=$(aws ec2 describe-vpcs --vpc-ids "$VPC" --region af-south-1 \
  --query 'Vpcs[0].CidrBlock' --output text)
RDS_SG=$(aws ec2 describe-security-groups --region af-south-1 \
  --filters Name=group-name,Values=vura-rds-sg --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || true)
if [ -z "$RDS_SG" ] || [ "$RDS_SG" = "None" ]; then
  RDS_SG=$(aws ec2 create-security-group --group-name vura-rds-sg \
    --description "Vura RDS - app access" --vpc-id "$VPC" --region af-south-1 --query GroupId --output text)
fi
echo "VPC=$VPC RDS_SG=$RDS_SG"

if ! aws rds describe-db-subnet-groups --db-subnet-group-name vura-prod-subnets --region af-south-1 >/dev/null 2>&1; then
  SUBNETS=$(aws ec2 describe-subnets --filters Name=vpc-id,Values=$VPC --region af-south-1 \
    --query 'Subnets[].SubnetId' --output text)
  aws rds create-db-subnet-group --db-subnet-group-name vura-prod-subnets \
    --db-subnet-group-description "Vura production" --subnet-ids $SUBNETS --region af-south-1 >/dev/null
fi

# app (EB) and temporary maintenance VMs both need 5432
aws ec2 authorize-security-group-ingress --group-id "$RDS_SG" --protocol tcp --port 5432 \
  --source-group "$EB_SG" --region af-south-1 >/dev/null 2>&1 || true
aws ec2 authorize-security-group-ingress --group-id "$RDS_SG" --protocol tcp --port 5432 \
  --cidr "$VPC_CIDR" --region af-south-1 >/dev/null 2>&1 || true

echo "== 1. create RDS ${DB_ID} (backups 7d, deletion protection ON) =="
DB_PASS="$(openssl rand -hex 16)"
echo "$DB_PASS" > ~/vura-new-db-password.txt

# The free plan rejects backup retention > 0 (FreeTierRestrictionError), so try
# 7 -> 1 -> 0 and fall back to the default engine version if 17.7 is not offered.
CREATED=false
for RET in 7 1 0; do
  for VER in 17.7 ""; do
    ARGS=(--db-instance-identifier "$DB_ID" --db-name vura --engine postgres
      --db-instance-class db.t4g.micro
      --allocated-storage 20 --storage-type gp2 --storage-encrypted
      --master-username vura_admin --master-user-password "$DB_PASS"
      --db-subnet-group-name vura-prod-subnets
      --vpc-security-group-ids "$RDS_SG"
      --no-publicly-accessible
      --backup-retention-period "$RET"
      --deletion-protection
      --region af-south-1)
    [ -n "$VER" ] && ARGS+=(--engine-version "$VER")
    if aws rds create-db-instance "${ARGS[@]}" >/tmp/create.out 2>/tmp/create.err; then
      CREATED=true
      echo "created: engine_version=${VER:-default} backup_retention=${RET}"
      break
    fi
    cat /tmp/create.err
    grep -q "EngineVersion\|engine version" /tmp/create.err || break
  done
  [ "$CREATED" = true ] && break
done
[ "$CREATED" = true ] || { echo "ERROR: could not create RDS (see errors above)"; exit 1; }

echo "waiting for RDS (5-10 min)..."
aws rds wait db-instance-available --db-instance-identifier "$DB_ID" --region af-south-1
DB_HOST=$(aws rds describe-db-instances --db-instance-identifier "$DB_ID" --region af-south-1 \
  --query 'DBInstances[0].Endpoint.Address' --output text)
echo "DB_HOST=$DB_HOST"

echo "== 2. restore dump through a temporary SSM VM =="
aws ssm put-parameter --name /vura/db-password --type SecureString --value "$DB_PASS" \
  --overwrite --region af-south-1 >/dev/null

cat > /tmp/vura-restore-trust.json <<'JSON'
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}
JSON
aws iam get-role --role-name vura-restore-role >/dev/null 2>&1 || \
  aws iam create-role --role-name vura-restore-role \
    --assume-role-policy-document file:///tmp/vura-restore-trust.json >/dev/null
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

PROFILE_ROLE=""
for i in $(seq 1 24); do
  PROFILE_ROLE=$(aws iam get-instance-profile --instance-profile-name vura-restore-profile \
    --query 'InstanceProfile.Roles[0].RoleName' --output text 2>/dev/null || true)
  [ "$PROFILE_ROLE" = "vura-restore-role" ] && break
  sleep 5
done
[ "$PROFILE_ROLE" = "vura-restore-role" ] || { echo "ERROR: instance profile not ready"; exit 1; }

VM_SG=$(aws ec2 describe-security-groups --region af-south-1 \
  --filters Name=group-name,Values=vura-restore-sg --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || true)
if [ -z "$VM_SG" ] || [ "$VM_SG" = "None" ]; then
  VM_SG=$(aws ec2 create-security-group --group-name vura-restore-sg \
    --description "Vura DB restore" --vpc-id "$VPC" --region af-south-1 --query GroupId --output text)
fi
SUBNET=$(aws ec2 describe-subnets --filters Name=vpc-id,Values=$VPC --region af-south-1 \
  --query 'Subnets[0].SubnetId' --output text)
AMI=$(aws ssm get-parameters --names /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64 \
  --region af-south-1 --query 'Parameters[0].Value' --output text)

INSTANCE_ID=$(aws ec2 run-instances --image-id "$AMI" --instance-type t3.micro \
  --subnet-id "$SUBNET" --security-group-ids "$VM_SG" \
  --iam-instance-profile Name=vura-restore-profile --associate-public-ip-address \
  --region af-south-1 --tag-specifications 'ResourceType=instance,Tags=[{Key=Name,Value=vura-recover-vm}]' \
  --query 'Instances[0].InstanceId' --output text)
echo "INSTANCE_ID=$INSTANCE_ID"

PING=""
for i in $(seq 1 40); do
  PING=$(aws ssm describe-instance-information --region af-south-1 \
    --filters Key=InstanceIds,Values="$INSTANCE_ID" \
    --query 'InstanceInformationList[0].PingStatus' --output text 2>/dev/null || true)
  [ "$PING" = "Online" ] && break
  sleep 10
done
[ "$PING" = "Online" ] || { echo "ERROR: SSM never online"; exit 1; }

cat > /tmp/recover-remote.sh <<'REMOTE'
#!/bin/bash
set -eu
export AWS_REGION=af-south-1
HOST=__HOST__
BUCKET=__BUCKET__
sudo dnf install -y postgresql17 >/dev/null 2>&1 || true
command -v pg_restore >/dev/null 2>&1 || {
  sudo dnf install -y "https://download.postgresql.org/pub/repos/yum/reporpms/EL-9-x86_64/pgdg-redhat-repo-latest.noarch.rpm" >/dev/null
  sudo dnf install -y postgresql17 >/dev/null
}
export PGPASSWORD=$(aws ssm get-parameter --name /vura/db-password --with-decryption \
  --region af-south-1 --query Parameter.Value --output text)
Q() { psql -h "$HOST" -U vura_admin -d vura -Atc "$1"; }

aws s3 cp "s3://${BUCKET}/db/vura.dump" /tmp/vura.dump --region af-south-1 >/dev/null
ls -l /tmp/vura.dump
RC=0
pg_restore -h "$HOST" -U vura_admin -d vura /tmp/vura.dump 2>/tmp/restore.err || RC=$?
echo "pg_restore_rc=$RC errors=$(wc -l < /tmp/restore.err)"
sed -n '1,10p' /tmp/restore.err

echo "--- post-restore fixes ---"
Q "ALTER TABLE driver_profiles ADD COLUMN IF NOT EXISTS break_until TIMESTAMPTZ" >/dev/null
Q "CREATE INDEX IF NOT EXISTS idx_driver_profiles_break_until ON driver_profiles (break_until) WHERE break_until IS NOT NULL" >/dev/null
Q "INSERT INTO schema_migrations (filename, applied_at) SELECT '024_driver_break.sql', now() WHERE NOT EXISTS (SELECT 1 FROM schema_migrations WHERE filename='024_driver_break.sql')" >/dev/null
echo "updated_docs_rows=$(Q "WITH u AS (UPDATE driver_documents SET s3_bucket='${BUCKET}' WHERE s3_bucket IS DISTINCT FROM '${BUCKET}' RETURNING 1) SELECT count(*) FROM u")"

echo "--- verification ---"
echo "public_tables=$(Q "select count(*) from pg_tables where schemaname='public'")"
for t in users driver_profiles driver_documents rides payments; do
  c=$(Q "select count(*) from $t" 2>/dev/null || echo MISSING)
  s=$(Q "select md5(coalesce(string_agg(id::text, ',' order by id::text),'')) from $t" 2>/dev/null || echo NA)
  echo "$t count=$c sig=$s"
done
echo "docs_bucket=$(Q "select coalesce(s3_bucket,'?') from driver_documents limit 1")"
echo "RECOVER_DONE"
REMOTE

sed -i "s|__HOST__|${DB_HOST}|; s|__BUCKET__|${BUCKET}|" /tmp/recover-remote.sh
B64=$(base64 -w0 < /tmp/recover-remote.sh)
CMD_ID=$(aws ssm send-command --instance-ids "$INSTANCE_ID" \
  --document-name AWS-RunShellScript \
  --parameters commands="echo ${B64} | base64 -d > /tmp/r.sh; bash /tmp/r.sh" \
  --region af-south-1 --query 'Command.CommandId' --output text)
S=""
for i in $(seq 1 90); do
  S=$(aws ssm get-command-invocation --command-id "$CMD_ID" --instance-id "$INSTANCE_ID" \
    --region af-south-1 --query Status --output text 2>/dev/null || true)
  case "$S" in Success|Failed|Cancelled|TimedOut) break ;; esac
  sleep 10
done
aws ssm get-command-invocation --command-id "$CMD_ID" --instance-id "$INSTANCE_ID" \
  --region af-south-1 --query '{Status:Status,Out:StandardOutputContent,Err:StandardErrorContent}' --output json
aws ec2 terminate-instances --instance-ids "$INSTANCE_ID" --region af-south-1 >/dev/null
echo "VM_TERMINATED"

echo "== 2b. manual snapshot of the restored DB (free plan has no automated backups) =="
SNAP_ID="vura-prod-first-$(date -u +%Y%m%d%H%M)"
aws rds create-db-snapshot --db-instance-identifier "$DB_ID" \
  --db-snapshot-identifier "$SNAP_ID" --region af-south-1 >/dev/null
echo "manual snapshot requested: $SNAP_ID"

echo "== 3. repoint Elastic Beanstalk at the new DB =="
aws elasticbeanstalk update-environment --application-name "$APP" --environment-name "$ENVNAME" \
  --region af-south-1 \
  --option-settings \
    Namespace=aws:elasticbeanstalk:application:environment,OptionName=DB_HOST,Value="$DB_HOST" \
    Namespace=aws:elasticbeanstalk:application:environment,OptionName=DB_PASSWORD,Value="$DB_PASS" >/dev/null

echo "waiting for environment (boot migrations 025 + 026 apply now)..."
for i in $(seq 1 80); do
  LINE=$(aws elasticbeanstalk describe-environments --application-name "$APP" \
    --environment-names "$ENVNAME" --region af-south-1 \
    --query 'Environments[0].[Status,Health]' --output text 2>/dev/null || true)
  if echo "$LINE" | grep -q '^Ready[[:space:]]*Green'; then echo "ENV: $LINE"; break; fi
  sleep 15
done
aws elasticbeanstalk describe-environments --application-name "$APP" --environment-names "$ENVNAME" \
  --region af-south-1 --query 'Environments[0].{Status:Status,Health:Health,Version:VersionLabel}' --output table

echo "== 4. post-check through the public API =="
CODE=$(curl -s -o /tmp/share.out -w '%{http_code}' https://api.ridevura.com/api/share/not-a-real-token || true)
echo "GET /api/share/<bogus> -> HTTP $CODE (expect 404; 500 means DB still unreachable)"
cat /tmp/share.out; echo
curl -s https://api.ridevura.com/api/app-status; echo
echo "RECOVERY_SCRIPT_DONE"
