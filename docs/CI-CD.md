# CI/CD and hardening plan

Reference standards: **AWS Well-Architected Framework** (Security + Operational
Excellence), **AWS DevOps Guidance**, **Practicing CI/CD on AWS**, **AWS
Prescriptive Guidance — GitHub OIDC**.

## Phase 0 — done in this PR (guardrails)

- `.github/workflows/ci.yml`
  - `server` job: `npm ci` → `tsc --noEmit` → ESLint → `vitest` unit tests →
    `npm audit --omit=dev --audit-level=high`
  - `integration` job: Postgres 17 service container on `127.0.0.1:55432/vura_test`
    running the `*.integration.test.ts` money-safety suites — green on a fresh
    container and required (the suites were made hermetic: MFA enrolment for the
    admin routes, migration 002 before the rc4 schema, compensation columns)
  - `secrets` job: `gitleaks detect --no-git` with `.gitleaks.toml`
- `.github/workflows/codeql.yml` — CodeQL (`security-extended`) on PR/push/weekly
  (code scanning is free for this public repo)
- `.github/dependabot.yml` — weekly npm (server + app) and GitHub Actions updates
- `server/eslint.config.mjs`, `server/.nvmrc` (Node 22), `.editorconfig`
- fixed `server/migrations/024_driver_break.sql` UTF-8 BOM (Supabase/Postgres
  rejected `\ufeff` at the start of the file, so the migration failed on every
  boot)
- removed 100 tracked scratch files (`_*.md`, `figma-ui/_*.mjs`, `server/_*.mjs`,
  `claude-session-summary/`, `vura-server.tar`, `e2e_ride_test.mjs`) — several
  probe scripts contained account passwords; see `SECURITY.md` for the rotation list
- `deploy/cape-town/*` no longer ships default DB passwords
- runtime dependency audit fixed: `ws` / `websocket-driver` advisories resolved
  via lockfile update (`npm audit --omit=dev` → 0 vulnerabilities)
- ESLint error clean-up (7 real findings fixed: `Function` type, useless
  assignments) — 40 warnings grandfathered with `--max-warnings=50`
- `ops/phase0-aws.sh` — RDS automated backups (7 days), SNS topic, 5 RDS
  CloudWatch alarms, monthly budget alarm

### Run the same checks locally

```bash
cd server
npm ci
npm run typecheck
npm run lint -- --max-warnings=50
npm test
npm audit --omit=dev --audit-level=high
```

### Enable branch protection (GitHub → Settings → Branches → `admin-v2-reconciled`)

- Require a pull request before merging (1 approval)
- Require status checks: `Server · typecheck · lint · unit tests · audit`,
  `Secret scan (gitleaks)`, `Analyze JavaScript / TypeScript`
- Require branches to be up to date; block force pushes and deletions
- (public repo) Settings → Code security → enable **Secret scanning** and
  **Push protection**, and **Dependabot alerts**

## Phase 1 — CD pipeline (implemented; setup below)

One-time GitHub setup:

1. **Variable** `AWS_DEPLOY_ROLE_ARN` (repo → Settings → Secrets and variables →
   Actions → **Variables** → New repository variable):
   `arn:aws:iam::433449445863:role/gha-vura-deploy`
   (created by `ops/github-oidc.yaml`; the stack also owns the artifact bucket
   `vura-deploy-artifacts-433449445863`).
2. **Environment** `production` (Settings → Environments → New environment):
   add yourself as a **required reviewer** to gate production deploys. The
   OIDC trust policy already allows the `environment:production` subject.
3. Run it: Actions → **Deploy production** → Run workflow on
   `admin-v2-reconciled`. (Trigger is manual in phase 1; uncomment the `push:`
   block in `.github/workflows/deploy.yml` to deploy automatically on merge.)

What `.github/workflows/deploy.yml` does:

- builds `server/dist` from source in Linux (stamp = last server-touching
  commit, passed via `BUILD_COMMIT`; verifies the built stamp)
- zips the repo without `.git` / `node_modules`
- assumes the AWS role via **OIDC** (no long-lived keys), uploads the bundle
  to `vura-deploy-artifacts-433449445863/versions/<label>.zip`, creates the
  EB application version `vura-<sha>-<run>`
- remembers the live version label as the rollback target
- `update-environment --version-label` → polls for `Ready/Green`
- smoke tests via the public API: `/health` = 200, `/api/app-status`
  `server_build` == expected stamp, `/api/share/<bogus>` = 404 (proves the DB
  is reachable — `/health` alone fails open)
- on any failure: prints the last EB events, automatically deploys the
  previous version label back and fails the run

Still to do in phase 1 / 2:

- EB log streaming to CloudWatch (30-day retention) + 5xx alarm, environment
  health alarm (RDS alarms + budget are already live from phase 0)
- staging environment (`vura-rider-staging`) between CI and production
- retire committed `server/dist` once every deploy goes through this workflow
- decide on the ALB (zero-downtime + health-checked rollback, ~$16–18/mo)
  vs SingleInstance (60–90 s blip per deploy)

## Phase 2 — IaC, secrets, history

- Terraform for S3, RDS, SGs, IAM, alarms, budget and Cloudflare DNS;
  EB environment recreated from the exact `create-environment` call used in
  the migration.
- Secrets Manager for `DB_PASSWORD`, `PAYSTACK_SECRET_LIVE`, `RESEND_API_KEY`,
  `FIREBASE_PRIVATE_KEY_B64`, `DEV_LOG_*`; rotate every key that ever lived in
  the frozen account `171180524226`.
- Rotate credentials exposed by the old probe scripts (see `SECURITY.md`).
- Optional: rewrite public git history with `git filter-repo` to purge the
  deleted probe scripts, then switch CI gitleaks to full-history mode.

## Phase 3 — app hardening (continuous)

- Zod validation at route boundaries; central error handler that never leaks stacks
- Structured logs (pino) with redaction + request IDs
- Mobile builds in Actions (signed APK/AAB; keystore in Secrets Manager) and
  Play upload via API
- Remove dead/legacy code and unused env vars; tighten ESLint file by file
