# Security policy

This repository is **public**. Treat everything committed here as world-readable.
Secrets belong in Elastic Beanstalk environment properties / AWS Secrets Manager
(phase 2 of the hardening plan) — never in source, tests, docs or scripts.

## Reporting

Email **ridevura@gmail.com** with the details; do not open a public issue for a
vulnerability.

## Secret-handling rules

- No `.env` files, dumps, service-account JSON, keystores, private keys or
  `_*` scratch/probe scripts in git (CI runs `gitleaks` on every PR).
- No default passwords in scripts. `deploy/cape-town/*` now require the
  operator to provide `OLD_DB_PASSWORD` / a new password.
- Firebase **web** API keys (`AIza…`) are public client configuration; they are
  allowlisted in `.gitleaks.toml` and are not treated as secrets. Firebase
  service-account keys and `sk_live_…` Paystack keys are secrets.
- Rotate any credential that has ever been pasted into a chat, a file, a shell
  history or an old AWS account.

## Known exposure from before the cleanup (rotate these)

The repository was public while it contained one-off `figma-ui/_*.mjs` probe
scripts. They were deleted from the current tree in phase 0, but they remain in
git history. The following must be treated as compromised and rotated:

| credential | where it was | action |
|---|---|---|
| `specials39u7@gmail.com` Firebase password | `figma-ui/_admin_probe.mjs` and other probes | change the password, sign out all sessions (`revokeRefreshTokens`), enable 2FA |
| test-account passwords (`FlowTest123!`, `VuraInvite2026!`) | probe scripts | rotate or delete `*@vura-test.dev` / `vura-invite-*` accounts |
| former RDS master password default | `deploy/cape-town/*.sh` | already rotated on the new RDS; the old account `171180524226` is frozen |
| `vura-devlog-key` default | docs only | production uses 32-char keys; local/default only |

`vura2thinkdifferent` still appears as the local scratch-database password in
integration tests; it is not a production credential on the new account.

## Controls in place (as of phase 0)

- `helmet`, rate limiting, CORS allowlist, admin MFA, admin audit log
- RDS reachable only from the EB security group; S3 public access blocked
- instance-profile credentials only (no static AWS keys in the app)
- CI: typecheck, ESLint, unit tests, production-dependency audit, gitleaks, CodeQL
- Dependabot for npm (server + app) and GitHub Actions
- `npm audit --omit=dev --audit-level=high` gate (runtime dependencies clean)
- operational alarms + budget alarm via `ops/phase0-aws.sh`
