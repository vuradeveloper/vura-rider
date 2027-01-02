#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# Vura — unblock rebuild-environment after the failed EB stack deletion.
#
# Why the rebuild failed: CloudFormation could not delete the EB security
# group sg-0858ddf7bfd82e260 because the RDS security group has an ingress rule
# that references it as its source ("has a dependent object"). EC2 refuses to
# delete a SG that another SG points at.
#
# Fix: remove every SG ingress rule that references the EB SG, re-add the plain
# 172.31.0.0/16 rule on the RDS SG (so the DB stays reachable from the VPC),
# then retry rebuild-environment.
#
# Run in CloudShell, account 433449445863:
#     bash ops/eb-fix-rebuild.sh
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail
export AWS_REGION=af-south-1

ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
[ "$ACCOUNT" = "433449445863" ] || { echo "WRONG ACCOUNT: $ACCOUNT"; exit 1; }

APP=vura-rider
ENVNAME=vura-rider-prod
EB_SG=sg-0858ddf7bfd82e260

echo "== EB now =="
aws elasticbeanstalk describe-environments --application-name "$APP" --environment-names "$ENVNAME" \
  --region af-south-1 --query 'Environments[0].[EnvironmentId,Status,Health]' --output text || true

echo "== non-terminated instances in the env =="
aws ec2 describe-instances --region af-south-1 \
  --filters "Name=tag:elasticbeanstalk:environment-name,Values=$ENVNAME" \
            "Name=instance-state-name,Values=pending,running,stopping,stopped" \
  --query 'Reservations[].Instances[].[InstanceId,State.Name]' --output text || true

echo "== SGs referencing $EB_SG (must be emptied) =="
python3 - "$EB_SG" <<'PY'
import json, subprocess, sys
eb = sys.argv[1]
R = ["--region", "af-south-1"]
refs = json.loads(subprocess.check_output(
    ["aws", "ec2", "describe-security-groups", *R,
     "--filters", f"Name=ip-permission.group-id,Values={eb}",
     "--query", "SecurityGroups[].GroupId", "--output", "json"]).decode())
if not refs:
    print("  none")
for g in refs:
    sg = json.loads(subprocess.check_output(
        ["aws", "ec2", "describe-security-groups", *R, "--group-ids", g, "--output", "json"]).decode())["SecurityGroups"][0]
    perms = [p for p in sg["IpPermissions"] if any(pair.get("GroupId") == eb for pair in p.get("UserIdGroupPairs", []))]
    if not perms:
        continue
    open("/tmp/revoke.json", "w").write(json.dumps(perms))
    subprocess.check_call(["aws", "ec2", "revoke-security-group-ingress", *R,
                           "--group-id", g, "--ip-permissions", "file:///tmp/revoke.json"])
    print(f"  revoked {len(perms)} rule(s) on {g} ({sg.get('GroupName')}) that referenced {eb}")
PY

echo "== ensure RDS SG still allows the VPC CIDR on 5432 =="
RDS_SG=$(aws rds describe-db-instances --db-instance-identifier vura-prod --region af-south-1 \
  --query 'DBInstances[0].VpcSecurityGroups[0].VpcSecurityGroupId' --output text)
VPC_CIDR=$(aws ec2 describe-vpcs --region af-south-1 --filters Name=isDefault,Values=true \
  --query 'Vpcs[0].CidrBlock' --output text)
aws ec2 authorize-security-group-ingress --group-id "$RDS_SG" --protocol tcp --port 5432 \
  --cidr "$VPC_CIDR" --region af-south-1 >/dev/null 2>&1 || true
aws ec2 describe-security-groups --group-ids "$RDS_SG" --region af-south-1 \
  --query 'SecurityGroups[0].IpPermissions[].[FromPort,ToPort,join(`,`,IpRanges[].CidrIp||`[]`),join(`,`,UserIdGroupPairs[].GroupId||`[]`)]' --output text

echo "== cloudformation stack state =="
EID=$(aws elasticbeanstalk describe-environments --application-name "$APP" --environment-names "$ENVNAME" \
  --region af-south-1 --query 'Environments[0].EnvironmentId' --output text)
STACK="awseb-$(echo "$EID" | sed 's/^e-/e-/')-stack"
echo "stack: $STACK"
aws cloudformation describe-stacks --stack-name "$STACK" --region af-south-1 \
  --query 'Stacks[0].[StackStatus,StackStatusReason]' --output text 2>/dev/null || echo "(describe failed)"

echo "== retry rebuild-environment =="
aws elasticbeanstalk rebuild-environment --environment-name "$ENVNAME" --region af-south-1 >/dev/null || true

for i in $(seq 1 80); do
  L=$(aws elasticbeanstalk describe-environments --application-name "$APP" --environment-names "$ENVNAME" \
    --region af-south-1 --query 'Environments[0].[Status,Health]' --output text 2>/dev/null || true)
  [ $((i % 3)) -eq 1 ] && echo "[$i] $L"
  case "$L" in Ready*) echo "ENV: $L"; break ;; esac
  sleep 15
done

echo "== status =="
aws elasticbeanstalk describe-environments --application-name "$APP" --environment-names "$ENVNAME" \
  --region af-south-1 --query 'Environments[0].{Status:Status,Health:Health,Version:VersionLabel,Updated:DateUpdated}' --output table
aws elasticbeanstalk describe-environment-health --environment-name "$ENVNAME" --attribute-names All \
  --region af-south-1 --query '{Status:Status,Color:Color,Causes:Causes}' --output json || true
echo "--- last events ---"
aws elasticbeanstalk describe-events --environment-name "$ENVNAME" --region af-south-1 \
  --max-items 10 --query 'Events[].[EventDate,Severity,Message]' --output text | cut -c1-200 || true

echo "== probe =="
CODE=$(curl -s -o /tmp/share.out -w '%{http_code}' https://api.ridevura.com/api/share/not-a-real-token || true)
echo "GET /api/share/<bogus> -> HTTP $CODE (expect 404)"
head -c 200 /tmp/share.out; echo
echo "FIX_REBUILD_DONE"
