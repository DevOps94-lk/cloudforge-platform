# Workflows

An index for maintainers. The design and the reasons behind it are in
[docs/ci-cd/CI-ARCHITECTURE.md](../../docs/ci-cd/CI-ARCHITECTURE.md) and
[docs/ci-cd/CD-ARCHITECTURE.md](../../docs/ci-cd/CD-ARCHITECTURE.md).

| Workflow | Runs on | What it does | Blocks merges? |
|---|---|---|---|
| [`ci.yml`](ci.yml) | PR to `main`, push to `main`, manual | Entry point: change detection, calls the `_*.yml` checks below, the `ci-required` gate; on `main` also `publish` and `deploy-staging` | **Yes** (`ci-required`) |
| `backend` job in [`ci.yml`](ci.yml) | Selected by change detection | `./mvnw verify`: unit + integration tests, jar | through `ci-required` |
| `frontend` job in [`ci.yml`](ci.yml) | Selected by change detection | Typecheck, lint, tests, production build | through `ci-required` |
| `e2e` job in [`ci.yml`](ci.yml) | Changes in `e2e/` or `.github/` | Type check of the Playwright journeys and listing of both suites (they run against an environment only in `deploy.yml`) | through `ci-required` |
| [`_images.yml`](_images.yml) | Called by `ci.yml` | Docker build, SBOM, Trivy image scan, smoke test, per component | through `ci-required` |
| [`_security.yml`](_security.yml) | Called by `ci.yml` | Gitleaks, Dependency review, Trivy repo scan | through `ci-required` |
| [`_workflow-lint.yml`](_workflow-lint.yml) | Called by `ci.yml` | actionlint, shellcheck, zizmor, script tests (`.github/scripts/tests/run-tests.sh`) | through `ci-required` |
| [`_terraform.yml`](_terraform.yml) | Called by `ci.yml` (when `infra/` or CI changed) | `terraform fmt -check`, then `init -backend=false -lockfile=readonly` + `validate` for every root | through `ci-required` |
| [`_publish.yml`](_publish.yml) | Called by `ci.yml`, push to `main` only, after `ci-required` | Push the tested images to ECR, sign their build provenance, verify it | No (after merge) |
| [`codeql.yml`](codeql.yml) | PR, push to `main`, weekly, manual | CodeQL SAST for Java and TypeScript | **Yes**, through the ruleset (new high/critical alerts) |
| [`deploy.yml`](deploy.yml) | Called by `ci.yml` (staging); manual (production, rollback) | Verify build provenance, roll out the verified digests to ECS (never pushes or signs) | No (after merge) |
| [`security-scheduled.yml`](security-scheduled.yml) | Weekly, manual | Full-history Gitleaks, all-severity Trivy to Code scanning, online zizmor audits | No (alerts) |
| [`scorecard.yml`](scorecard.yml) | Weekly, branch protection change, manual | OpenSSF Scorecard to Code scanning and scorecard.dev | No (advisory) |

Files starting with `_` have **only** a `workflow_call` trigger: they run when `ci.yml` calls them, never on
their own. That keeps one required check (`ci-required`) for everything.

## Reusable workflow: `_images.yml`

| Input | Type | Required | Description |
|---|---|---|---|
| `components` | string (JSON list) | yes | Components to build, e.g. `["backend","frontend"]` (from the `changes` job) |

The other `_*.yml` workflows take no inputs.

## Reusable workflow: `deploy.yml`

Called with `uses: ./.github/workflows/deploy.yml` (from `ci.yml`) or started from **Actions → Deploy → Run workflow**.

| Input | Type | Required | Default | Description |
|---|---|---|---|---|
| `environment` | string (`staging` / `production`) | yes | | GitHub environment and ECS cluster `cloudforge-<environment>` |
| `image_tag` | string | yes | | Full 40-character commit SHA; `_publish.yml` must have published its images |

The caller must grant `contents: read`, `id-token: write` and `attestations: read`. Calls from `ci.yml` run in
automatic mode (an older commit than the running one is skipped); manual runs deploy exactly the SHA given.

## Reusable workflow: `_publish.yml`

No inputs. Outputs `backend-digest` and `frontend-digest` (verified `sha256:` manifest digests). The caller must
grant `contents: read`, `id-token: write` and `attestations: write`, and must call it only for pushes to `main`:
its signature is what every deployment trusts.

## Composite actions (`.github/actions/`)

| Action | Used by | What it does | Outputs |
|---|---|---|---|
| [`setup-backend`](../actions/setup-backend/action.yml) | the backend job in `ci.yml`, `_security.yml` (trivy), `security-scheduled.yml` | Temurin JDK 21, Maven's HTTP retry settings (`MAVEN_ARGS`) and **restore** of the Maven cache. Only the backend job in `ci.yml` saves the cache | `cache-hit`, `cache-key`, `cache-paths` |

## Scripts (`.github/scripts/`)

Logic longer than a few lines lives here, so it can run locally and is checked by ShellCheck.

| Script | Used by | What it does |
|---|---|---|
| `maven-resolve-with-retry.sh` | `_security.yml`, `security-scheduled.yml` | `./mvnw test-compile` (fills `~/.m2` for the offline Trivy scan) with waits for Maven Central rate limits |
| `smoke-test-backend-image.sh`, `smoke-test-frontend-image.sh` | `_images.yml` | Run the image hardened (read-only, non-root, no capabilities) and check it answers |
| `ecr-push-images.sh` | `_publish.yml` | Push the tested image tars to ECR and check the pushed manifest is the tested image; recover unsigned tags only when independently pushing the tested tar reproduces the exact digest |
| `verify-image-provenance.sh` | `_publish.yml`, `deploy.yml` | Resolve both tags to digests once, `gh attestation verify` them (signer `_publish.yml`, `main`, exact commit); output the digests |
| `ecs-deploy.sh` | `deploy.yml` | Register task definitions pinned by digest, start ECS blue/green deployments (backend then frontend), check through CloudFront during the bake that this commit answered and works (page, bundle, versions, test-user sign-in), run the end-to-end journeys (`E2E_COMMAND`, without AWS credentials), wait for both to finish, confirm the running digests, roll updated services back to blue on failure |
| `staging-receipt.sh` | `deploy.yml` | Staging records the verified image pair after a release check with the signed-in user (create-only SSM parameter); production refuses any other pair |
| `release-summary.sh` | `deploy.yml` (production) | Before the approval: the commit, its successful staging deployment, and forward/re-run/rollback compared with production (GitHub API and git only) |
| `check_migrations.py` | `ci.yml` (`Backend / Migration safety`) | Refuses new Flyway migrations that would break the previous backend version during the bake or after a rollback, and edits to existing migrations |
| `lib/ecr.sh` | `ecr-push-images.sh`, `verify-image-provenance.sh` | Shared helpers: ECR digest lookup (only "image not found" counts as missing), manifest IDs, provenance verification |
| `tests/run-tests.sh` | `_workflow-lint.yml` | Scenario tests for the scripts above with mocked `aws`, `docker` and `gh` (no cloud access) |
| `tests/test_check_migrations.py`, `tests/test_classify_changes.py` | `_workflow-lint.yml` | Unit tests of the two Python scripts |

## Conventions

- **Pin everything.** Actions by full commit SHA with the version in a comment, scanner images by digest.
  Dependabot updates the action pins (workflows and `.github/actions/*`); scanner digests are updated by hand,
  in every file that uses them (`grep -rn "_IMAGE:" .github/workflows`; CI-ARCHITECTURE.md section 6).
- **Local references** (`uses: ./…`) carry `# zizmor: ignore[self-repository]`: actionlint can't parse
  GitHub's newer `$/…` form yet. Switch them all together when it can.
- **No permissions by default.** Each workflow starts with `permissions: {}`; each job asks for what it needs.
- **`persist-credentials: false`** on every checkout.
- **Untrusted values go through `env:`**, never `${{ }}` inside `run:` (script injection).
- **New checks** go into the matching `_*.yml` file (or a new `_*.yml` called from `ci.yml`, with its calling
  job added to `needs:` of `ci-required`). Never give a check its own `on: pull_request`: `ci-required` is the
  only required status check and can't see other workflows.
- **Called workflows declare their own `env` and `permissions`**: nothing is inherited from `ci.yml`, and a
  called job gets at most what its calling job grants.
- **Before pushing a workflow change**, run actionlint, ShellCheck, zizmor and `.github/scripts/tests/run-tests.sh` (commands in CI-ARCHITECTURE.md section 11).
- **actionlint config** ([`.github/actionlint.yaml`](../actionlint.yaml)) ignores exactly one message: `queue` in `deploy.yml`'s concurrency, which actionlint 1.7.12 doesn't know yet. Remove it once actionlint supports `queue`.
