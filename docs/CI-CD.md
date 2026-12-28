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

## Phase 1 — CD pipeline (next)

1. Deploy `ops/github-oidc.yaml` → `AWS_DEPLOY_ROLE_ARN` repo variable.
2. `.github/workflows/deploy.yml`
   - on push to the deploy branch → `npm run build` in `server` (fresh `dist`,
     `BUILD_COMMIT` = SHA), zip the repo without `node_modules`/`.git`,
     upload to the artifact bucket, `create-application-version`
     `vura-<sha>-<run>`, then `update-environment` against the EB environment
   - staging first (`vura-rider-staging`), smoke tests (`/health`,
     `/api/app-status` build == SHA), manual approval (GitHub Environment
     `production`), then production, then post-deploy smoke + automatic
     rollback to the previous version label on failure
   - retire `server/dist` from git once the pipeline builds it
3. Enable EB log streaming to CloudWatch (30-day retention) + alarm on 5xx
   metric filter and environment health.
4. Decide on the ALB (zero-downtime + health-checked rollback, ~$16–18/mo)
   vs SingleInstance (60–90 s blip per deploy).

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
