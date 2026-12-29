#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# Vura — recover EB after the aborted DB-password config updates.
#
# Run in CloudShell, account 433449445863:
#     bash ops/eb-recover-rebuild.sh
#
# Situation:
#   - RDS vura-prod is restored and verified (users 72 / drivers 31 / docs 45 /
#     rides 260 / payments 38).
#   - The two update-environment calls that tried to set the NEW DB password
#     timed out after ~35 min and EB reverted the config, so EB currently holds
#     the OLD password. The instance is wedged (not sending health data, no SSM).
#
# Approach: instead of pushing a config change through the wedged instance,
#   (a) if EB holds the OLD password, set the RDS master password to THAT value
#       so the existing EB config is already correct (no deployment needed);
#   (b) rebuild-environment -> fresh instance boots with the existing config
#       and connects on first try.
#   If EB already holds the NEW password (from $HOME/vura-new-db-password.txt)
#   the RDS password is left as is and only the rebuild runs.
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail
export AWS_REGION=af-south-1

ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
[ "$ACCOUNT" = "433449445863" ] || { echo "WRONG ACCOUNT: $ACCOUNT"; exit 1; }

APP=vura-rider
ENVNAME=vura-rider-prod
DB_ID=vura-prod
PASS_FILE="$HOME/vura-new-db-password.txt"
[ -s "$PASS_FILE" ] || { echo "ERROR: missing $PASS_FILE"; exit 1; }
NEW_PASS=$(tr -d '[:space:]' < "$PASS_FILE")

CUR_PASS=$(aws elasticbeanstalk describe-configuration-settings --application-name "$APP" \
  --environment-name "$ENVNAME" --region af-south-1 \
  --query "ConfigurationSettings[0].OptionSettings[?OptionName=='DB_PASSWORD'].Value | [0]" --output text)
CUR_HOST=$(aws elasticbeanstalk describe-configuration-settings --application-name "$APP" \
  --environment-name "$ENVNAME" --region af-south-1 \
  --query "ConfigurationSettings[0].OptionSettings[?OptionName=='DB_HOST'].Value | [0]" --output text)
DB_HOST=$(aws rds describe-db-instances --db-instance-identifier "$DB_ID" --region af-south-1 \
  --query 'DBInstances[0].Endpoint.Address' --output text)
echo "EB DB_HOST=$CUR_HOST  RDS=$DB_HOST"
[ "$CUR_HOST" = "$DB_HOST" ] || echo "WARN: EB DB_HOST differs from the RDS endpoint"

if [ "$CUR_PASS" = "$NEW_PASS" ]; then
  echo "EB config already holds the NEW DB password — leaving RDS password as is."
else
  echo "EB config holds the OLD DB password — setting the RDS master password to match it."
  aws rds modify-db-instance --db-instance-identifier "$DB_ID" \
    --master-user-password "$CUR_PASS" --apply-immediately --region af-south-1 >/dev/null
  aws rds wait db-instance-available --db-instance-identifier "$DB_ID" --region af-south-1
  echo "$CUR_PASS" > "$PASS_FILE"
  echo "RDS master password now matches EB config (file updated to match)."
fi

echo "== rebuild environment (fresh instance) =="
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

echo "== probe =="
CODE=$(curl -s -o /tmp/share.out -w '%{http_code}' https://api.ridevura.com/api/share/not-a-real-token || true)
echo "GET /api/share/<bogus> -> HTTP $CODE (expect 404)"
head -c 200 /tmp/share.out; echo

echo "== diag (if key available) =="
KEY=$(python3 -c "import json,os;print([o['Value'] for o in json.load(open(os.path.expanduser('~/vura-eb-options.json'))) if o['OptionName']=='DEV_LOG_READ_KEY'][0])" 2>/dev/null || true)
if [ -n "${KEY:-}" ]; then
  curl -s -m 30 "https://api.ridevura.com/api/dev/diag?key=$KEY&cb=$(date +%s)" > /tmp/diag.json || true
  python3 - <<'PY'
import json
try:
    d = json.load(open('/tmp/diag.json'))
except Exception as e:
    print("diag parse failed:", e); raise SystemExit(0)
if 'build' not in d:
    print("diag error:", str(d)[:300]); raise SystemExit(0)
cd = d.get('carDb') or {}
last = (d.get('migrations') or {}).get('lastRun') or {}
print("build        :", (d.get('build') or {}).get('commit'))
print("drivers_total:", cd.get('drivers_total'), "| images_total:", cd.get('images_total'))
print("migrations   : applied=%s skipped=%s failed=%s" % (last.get('applied'), last.get('skipped'), last.get('failed')))
print("storage      :", {k: (d.get('storage') or {}).get(k) for k in ('bucket','staticKeysInEnv')})
PY
fi
echo "REBUILD_SCRIPT_DONE"
