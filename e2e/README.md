# End-to-end tests

Playwright journeys that run against a **deployed** CloudForge, through CloudFront, like a user. The deploy
workflow runs them while the new version bakes (blue/green), so a failure moves traffic back to the old
version. Architecture: [docs/ci-cd/CD-ARCHITECTURE.md](../docs/ci-cd/CD-ARCHITECTURE.md).

| Suite | Where | What | Accounts |
|---|---|---|---|
| `limited` | production | Read-only: versions are this commit, anonymous calls are refused, the smoke-test user signs in on the page, the main screens load, the API answers for that user and refuses an admin endpoint | `SMOKE_TEST_*` |
| `full` | staging | `limited`, plus one whole request: an engineer asks for a Kubernetes namespace, can't approve it, the manager approves it in the UI, the mock worker provisions it, the audit trail and the notification show it | `SMOKE_TEST_*`, `E2E_ENGINEER_*`, `E2E_MANAGER_*` |

The `full` suite needs staging's mock provisioning worker (`mock_provisioning_worker = true` in
`infra/envs/staging`). It never provisions anything real. Each run leaves one small provisioned request
named `e2e-…` in staging.

## Environment variables

| Name | Needed by | Notes |
|---|---|---|
| `APP_URL` | both | e.g. `https://d123.cloudfront.net`, no trailing slash |
| `E2E_SUITE` | both | `full` or `limited` (default `limited`) |
| `EXPECTED_REVISION` | optional | Commit SHA that `/api/version` and `/version.json` must report; the deploy sets it |
| `SMOKE_TEST_EMAIL`, `SMOKE_TEST_PASSWORD` | both | The environment's smoke-test user |
| `E2E_ENGINEER_EMAIL`, `E2E_ENGINEER_PASSWORD` | `full` | Created by `setup-staging.mjs` |
| `E2E_MANAGER_EMAIL`, `E2E_MANAGER_PASSWORD` | `full` | Created by `setup-staging.mjs` |

Traces are off on purpose: they would record the passwords typed into the sign-in form. A failure keeps
only a screenshot (`test-results/`).

## Staging accounts (once per staging, and after every `staging.sh up`)

`setup-staging.mjs` creates or repairs the team, the manager, the engineer and the namespace policy
through the admin API. The usage is at the top of the script. Use the same emails and passwords as the
GitHub `staging` environment's variables and secrets.

## Run from your machine

```bash
cd e2e
npm ci
npx playwright install chromium
export APP_URL=https://… E2E_SUITE=full SMOKE_TEST_EMAIL=… E2E_ENGINEER_EMAIL=… E2E_MANAGER_EMAIL=…
read -rs SMOKE_TEST_PASSWORD; export SMOKE_TEST_PASSWORD      # likewise the two E2E passwords
npx playwright test
```

`npm run typecheck` and `E2E_SUITE=full npm run list` need no environment; CI runs them on every change here.
