<!-- Keep it short. Delete sections that do not apply. -->

## What changed

<!-- One or two sentences. Link the issue/ride/admin screen if relevant. -->

## Why

<!-- The bug or requirement. For deploys, say whether prod or staging. -->

## Checks

- [ ] CI is green (typecheck · lint · unit tests · audit · secret scan)
- [ ] New/changed behaviour has a test, or the PR explains why it cannot
- [ ] No secrets, dumps, service-account JSON or scratch `_*` files added
- [ ] If a migration is included: it is idempotent, has no BOM, and was run against a scratch DB
- [ ] If the server `src` changed: `server/dist` was rebuilt in the same PR (or the PR says "dist-bot" — phase 1)

## Deploy notes

<!-- Anything the on-call / next deployer must know: env var, migration, rollback. -->
