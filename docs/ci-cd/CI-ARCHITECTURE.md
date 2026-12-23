# CloudForge CI architecture

> Scope: continuous **integration**. The CI jobs build and test the production images and hold no
> cloud credentials. CI can never trigger real provisioning: the backend's providers are `disabled`
> by default, and the tests use scripted fakes (see ADR-0008). Delivery, meaning the
> `deploy-staging` job after `ci-required` on `main` and the manual production promotion, is
> described in [CD-ARCHITECTURE.md](CD-ARCHITECTURE.md). Only those deploy jobs get AWS access,
> through OIDC.

## 1. Overview

Five GitHub Actions workflows (an index for maintainers: [`.github/workflows/README.md`](../../.github/workflows/README.md)):

| Workflow | Triggers | Purpose | Blocks merges? |
|---|---|---|---|
| [`ci.yml`](../../.github/workflows/ci.yml) | PR to `main`, push to `main`, manual | The entry point: detects changes, runs the backend and frontend jobs and calls reusable check workflows, aggregates them into `ci-required`; on `main` also deploys to staging | **Yes**, through `ci-required` |
| [`codeql.yml`](../../.github/workflows/codeql.yml) | PR to `main`, push to `main`, weekly, manual | CodeQL SAST for Java and TypeScript, results in Code scanning | **Yes**, for new high/critical alerts (ruleset, see [CodeQL](#codeql)) |
| [`deploy.yml`](../../.github/workflows/deploy.yml) | Called by `ci.yml` (staging), manual (production promotion, rollback) | Verifies a commit's published images and deploys their digests to an ECS environment; see [CD-ARCHITECTURE.md](CD-ARCHITECTURE.md) | No (runs after merge) |
| [`security-scheduled.yml`](../../.github/workflows/security-scheduled.yml) | Weekly, manual; the Trivy job also on push to `main` | Full-history secret scan, full vulnerability scan to Code scanning, online workflow audits | No (alerts and notifications) |
| [`scorecard.yml`](../../.github/workflows/scorecard.yml) | Weekly, branch protection change, manual | OpenSSF Scorecard: rates the repository's supply-chain practices, results in Code scanning and on scorecard.dev | No (advisory) |

The backend and frontend jobs run directly in `ci.yml`. The following workflows are reusable. They have only a `workflow_call` trigger, so they never run
on their own and are part of `ci-required` through their calling job:

| Called workflow | Calling job in `ci.yml` | Jobs inside |
|---|---|---|
| [`_images.yml`](../../.github/workflows/_images.yml) | `images` | One per component: build, SBOM, Trivy image scan, smoke test |
| [`_security.yml`](../../.github/workflows/_security.yml) | `security` | `secrets` (Gitleaks), `dependency-review`, `trivy` |
| [`_terraform.yml`](../../.github/workflows/_terraform.yml) | `terraform` | `terraform fmt -check`; `init -backend=false -lockfile=readonly` and `validate` for `bootstrap`, `global`, `envs/staging`, `envs/production` |
| [`_workflow-lint.yml`](../../.github/workflows/_workflow-lint.yml) | `workflows` | actionlint, shellcheck, zizmor, script tests |
| [`_publish.yml`](../../.github/workflows/_publish.yml) | `publish` (push to `main` only, after `ci-required`) | Push the tested images to ECR, sign their build provenance, verify it; see [CD-ARCHITECTURE.md](CD-ARCHITECTURE.md#publish) |

On a pull request the checks appear as `<calling job> / <job>`, for example `Backend / Build and test` or
`Image / backend`. The ruleset requires only `ci-required`, so these names can change without touching it.

Supporting files: [`dependabot.yml`](../../.github/dependabot.yml), [`CODEOWNERS`](../../.github/CODEOWNERS),
[`.gitleaks.toml`](../../.gitleaks.toml), [`.trivyignore.yaml`](../../.trivyignore.yaml), [`frontend/.nvmrc`](../../frontend/.nvmrc),
the composite action [`.github/actions/setup-backend`](../../.github/actions/setup-backend/action.yml) (JDK 21 and the
Maven cache, shared by every job that runs `./mvnw`), and the scripts in [`.github/scripts/`](../../.github/scripts/):
image smoke tests, the Maven download retry, the ECR push, the image provenance check and the ECS deployment
(with shared helpers in `lib/` and mocked scenario tests in `tests/`).

**Where logic lives.** Workflow YAML only wires jobs together. Anything longer than a few lines is a script in
`.github/scripts/` (runnable and testable locally, checked by ShellCheck), and steps repeated across jobs are a
composite action in `.github/actions/`. Reusable checks are called from `ci.yml` because `ci-required` can only `needs:` jobs of its own workflow, so
separately triggered workflows would each need their own required check.

### Pull request pipeline

```mermaid
flowchart TD
    PR[Pull request to main] --> C[changes<br/>which stacks changed?]
    PR --> S[secrets<br/>Gitleaks on new commits]
    PR --> D[dependency-review<br/>new vulnerable deps]
    PR --> T[trivy<br/>deps, Dockerfiles, Terraform]
    PR --> W[workflows<br/>actionlint, zizmor, script tests]
    C -->|infra/** or workflows changed| TF[terraform<br/>fmt + validate]
    PR -.-> Q[CodeQL<br/>separate workflow, merge ruleset]

    C -->|backend/** or workflows changed| B[backend<br/>./mvnw verify]
    C -->|frontend/** or workflows changed| F[frontend<br/>npm ci, typecheck, lint, test, build]
    C -->|per changed stack| I[images<br/>docker build, Trivy image scan,<br/>SBOM, smoke test]

    C --> R[ci-required]
    B --> R
    F --> R
    I --> R
    S --> R
    D --> R
    T --> R
    W --> R
    TF --> R

    R --> G{Every job succeeded<br/>or was intentionally skipped?}
    G -->|Yes| M[Eligible for review and merge]
    G -->|No| X[Fix the failing job]
    M -.->|after merge, on main only| P[publish<br/>_publish.yml: ECR push + signed provenance]
    P -.-> DS[deploy-staging<br/>deploy.yml, see CD-ARCHITECTURE.md]
```

All jobs except `backend`, `frontend`, `images` and `terraform` start immediately and run in parallel; those wait
only for the few-second `changes` job. `ci-required` waits for everything. On `main`, `publish` and then
`deploy-staging` run after `ci-required` succeeds; they never run for a pull request, which has no AWS,
signing or attestation permission.

## 2. Workflow responsibilities

### `ci.yml` and the workflows it calls

| Job (calling job → file) | What it does | Runs when |
|---|---|---|
| `changes` | `git diff base...head` to decide whether backend and/or frontend changed, and which images to build | always |
| `backend` in `ci.yml` | Java 21 (Temurin) + Maven wrapper: `./mvnw verify` | backend or CI files changed; on `main`, any application or CI change |
| `frontend` in `ci.yml` | Node from `.nvmrc`: `npm ci`, `typecheck`, `lint`, `test:run`, `build` | frontend or CI files changed; on `main`, any application or CI change |
| `images` → `_images.yml` (matrix: `backend`, `frontend`) | Builds the component's production image from its `Dockerfile`, scans the built image with Trivy, generates a CycloneDX SBOM and runs the smoke test (section 4a) | same conditions as the component's job |
| `security` → `_security.yml`: `secrets` | Gitleaks on the commits the PR/push adds | always |
| `security` → `_security.yml`: `dependency-review` | Blocks PRs that **add** a dependency with a HIGH/CRITICAL advisory | pull requests (skipped on pushes; `security` still succeeds) |
| `security` → `_security.yml`: `trivy` | Fixable HIGH/CRITICAL vulnerabilities in `pom.xml`/`package-lock.json`; HIGH/CRITICAL misconfigurations in the Dockerfiles and the Terraform in `infra/` | always |
| `terraform` → `_terraform.yml` | `terraform fmt -check -recursive`, then `init -backend=false -lockfile=readonly` + `validate` for every root, in the digest-pinned `hashicorp/terraform` image. No backend, no AWS credentials | `infra/` or CI files changed (PRs and `main`); manual runs |
| `workflows` → `_workflow-lint.yml` | actionlint (incl. ShellCheck) and zizmor (offline) over `.github/workflows`; ShellCheck over `.github/scripts` (incl. `lib/`, `tests/`); `.github/scripts/tests/run-tests.sh` (mocked `aws`/`docker`/`gh`) | always |
| `ci-required` | Aggregates all of the above into one status | always (`if: always()`) |
| `publish` | Calls `_publish.yml`: pushes this run's tested images to ECR, signs their build provenance, verifies it | push to `main` with an image change, after `ci-required` succeeded, when the repository variable `CD_STAGING_ENABLED` is `true` |
| `deploy-staging` | Calls `deploy.yml`: verifies the published images and rolls their digests out to the staging ECS services | after `publish` succeeded |

### Trigger conditions

- **Pull requests to `main`:** full PR pipeline. A new commit cancels that PR's previous run (concurrency group `ci-pr-<number>`).
- **Concurrency on `main`:** every push gets its own group (`ci-run-<run id>`), so no merged commit's run is
  cancelled or replaced. Deployments are queued per environment in `deploy.yml` (see
  [CD-ARCHITECTURE.md](CD-ARCHITECTURE.md#concurrency)).
- **Push to `main`** (a merge), compared with the previous `main` commit:
  - **any change in `backend/`, `frontend/` or the CI files:** everything runs (both stacks and both images, because a
    deployment needs both images of the commit), nothing is cancelled, artifacts are stored and (once enabled)
    published and deployed to staging;
  - **docs- or Terraform-only:** only the security checks (and, for `infra/`, `terraform`) run. The change was tested in its pull request and
    changes no image, so nothing is built and nothing is deployed.
  - no usable previous commit (new branch, force push): full validation.
- **`workflow_dispatch`:** manual full run (useful after changing repository settings).
- The workflows have **no workflow-level `paths:` filters**. That keeps `ci-required` reporting on every PR; path skipping is done per job (see section 7).

## 3. Backend validation

```
./mvnw --batch-mode --no-transfer-progress verify
```

Checked in the effective POM rather than assumed. The Spring Boot parent binds failsafe's
`integration-test` and `verify` goals, so this single command runs:

| Phase | What happens |
|---|---|
| validate | POM and wrapper are valid |
| compile / test-compile | `javac` for Java 21 |
| test | **surefire**: 23 `*Test` classes (unit and web-slice tests, Mockito) |
| package | Spring Boot executable jar (`target/backend-*.jar`) |
| integration-test | **failsafe**: 11 `*IT` classes against PostgreSQL 17 started by **Testcontainers** (`TestcontainersConfiguration`) |
| verify | fails the build if any integration test failed |

- No database service is configured and no real database is ever reachable. Each run gets throwaway containers from the runner's Docker.
- **Maven cache** (`~/.m2/repository` and the Maven distribution in `~/.m2/wrapper`), key: hash of every `backend/**/pom.xml` and
  everything in `backend/.mvn/` (wrapper properties, and any `maven.config`/`extensions.xml` added later), restored by the [`setup-backend`](../../.github/actions/setup-backend/action.yml) action. **Only this job saves it**, because `verify` needs every plugin and test dependency; the
  `trivy` job and the weekly scan only restore it. It is saved even when tests fail, and after a `pom.xml` change
  the previous cache is restored first, so only new artifacts are downloaded.
  An earlier setup (setup-java's built-in cache in both jobs) shared one key; the faster `trivy` job always saved
  first with an incomplete set, so every backend run downloaded all Maven plugins and hit Maven Central's
  HTTP 429 rate limit.
- Surefire and failsafe XML reports are uploaded as `backend-test-reports-<sha>` (14 days), including on failure.

## 4. Frontend validation

| Step | Command | Notes |
|---|---|---|
| Node | `.nvmrc` → Node 22 | matches `engines` |
| Install | `npm ci --no-audit --no-fund` | lockfile-exact; fails if `package-lock.json` is out of sync |
| Types | `npm run typecheck` | `tsc -b` strict |
| Lint | `npm run lint` | ESLint, `typescript-eslint` strict type-checked + React hooks |
| Tests | `npm run test:run -- --reporter=default --reporter=junit …` | Vitest; JUnit report uploaded as `frontend-test-report-<sha>` |
| Build | `npm run build` | typecheck + Vite production build |

**Formatting is not checked:** neither project has a formatter configured (no Prettier, Spotless or
Checkstyle). Adding one is a team decision (it reformats every file), so it's listed under
[future improvements](#14-future-improvements) instead of being invented here.

## 4a. Production images

The `images` job builds exactly what would be deployed: `backend/Dockerfile` and `frontend/Dockerfile`,
unchanged. It never pushes to a registry.

| Step | What happens | Fails the build when |
|---|---|---|
| Build | `docker/build-push-action` (BuildKit), `load: true`, `push: false`. Tag `cloudforge-<component>:ci-<sha>`; OCI labels `version`, `revision` (commit) and `source`. Layer cache in the GitHub Actions cache, one scope per component | the Dockerfile doesn't build |
| SBOM | Trivy writes a CycloneDX inventory of the image (OS packages, every jar or npm package inside) | never (it's a record) |
| Scan | Trivy on the **built image**: OS packages of the base image and libraries bundled into it, plus secrets accidentally baked into a layer | a fixable HIGH/CRITICAL vulnerability or any secret, unless baselined in `.trivyignore.yaml` |
| Smoke test | `.github/scripts/smoke-test-<component>-image.sh` starts the image locked down: `--read-only`, `--cap-drop ALL`, `no-new-privileges`, non-root | any check below fails |

The image scan is separate from the `trivy` job on purpose: the repository scan sees `pom.xml`,
`package-lock.json` and the Dockerfiles, but not what the base images contain. The frontend image
first failed this scan on 5 fixable Alpine packages (curl, libcurl, brotli, libexpat) that the newest
`nginx-unprivileged` release still ships, which is why both Dockerfiles apply OS security updates at
build time (`apt-get upgrade` / `apk upgrade`).

**Smoke test checks**

| Backend (with a throwaway PostgreSQL 17 and random credentials) | Frontend (no backend) |
|---|---|
| Starts; Flyway migrates the empty database; `/actuator/health/readiness` is UP within 3 minutes | `/healthz` answers 200 |
| Liveness is UP; runs as uid 10001 | Runs as uid 101 |
| `/api/users/me` without a token → 401; `/v3/api-docs` is not served | `/` is the SPA; `/requests/123` falls back to it |
| The bootstrap admin logs in and `/api/users/me` with the token → 200 | Security headers (CSP, nosniff, DENY); `index.html` is `no-cache`, `/assets/*` immutable |
| No `ERROR` lines in the log | No source maps shipped; `/api` reaches the proxy (502 without a backend) |

On failure the script prints the container log. Both scripts also run locally (section 11).

**Base images are pinned by exact version and digest**, written out in each `FROM` line so Dependabot
(`docker` ecosystem) can update tag and digest together:

| Image | Used for |
|---|---|
| `eclipse-temurin:21.0.13.1_2-jdk-noble@sha256:4dea56dc…` | backend build and `jlink` stages |
| `ubuntu:24.04@sha256:9c7f200c…` | backend runtime |
| `node:22.23.5-alpine3.24@sha256:1314fb30…` | frontend build |
| `nginxinc/nginx-unprivileged:1.31.7-alpine3.24@sha256:b5047b9b…` | frontend runtime |

## 5. Security scanning

### Tools and why each one is here

| Tool | Finds | Where | Why not something else |
|---|---|---|---|
| **Gitleaks** | committed secrets | PR (new commits), weekly (full history) | Fast, offline, good default rules |
| **Dependency Review** | vulnerable dependencies *added* by a PR | PR | GitHub-native, knows exactly what the PR changes |
| **Trivy** | known CVEs in all dependencies (incl. transitive Maven), Dockerfile misconfigurations; in the `images` job also the built images' OS packages and baked-in secrets | PR (gate), weekly (full report) | Covers transitive Maven deps that GitHub's static `pom.xml` graph doesn't |
| **CodeQL** | code vulnerabilities (injection, auth flaws…) in Java and TypeScript | PR, main, weekly | GitHub-native SAST, free for public repos |
| **actionlint** | broken workflow syntax/expressions, shell bugs (ShellCheck) | PR | Catches CI breakage before merge |
| **zizmor** | insecure workflow patterns (injection, over-broad permissions, credential persistence, unpinned actions) | PR (offline), weekly (online audits) | Purpose-built for GitHub Actions security |

Two implementation details that matter, both found while testing the jobs locally:

- **Gitleaks can pass while scanning nothing.** The mounted checkout belongs to a different user than git inside the container, so git refuses it ("dubious ownership") and Gitleaks still exits 0. The jobs therefore pass a `safe.directory=/repo` exception through git's environment-based config, and a **guard fails the job if the range contains commits but Gitleaks reports scanning 0**.
- **Trivy must not fetch Maven POMs itself.** Resolving `pom.xml` makes Trivy download every transitive POM from Maven Central, which answered `429 Too Many Requests`; shared runner IPs make that likely. The jobs first run `./mvnw test-compile` into the cached local repository (not `dependency:resolve`: its plugin is never in the cache the backend job saves, so it was downloaded on every run, got HTTP 429 and timed the job out), mount it read-only into the container, and scan with `--offline-scan`. Maven itself can get the same 429 when the dependency cache misses (any `pom.xml` change) and several jobs download everything at once, so that step runs through `.github/scripts/maven-resolve-with-retry.sh`: 4 attempts, waiting 30, 60 and 120 s, each attempt keeping what the previous one downloaded.
  Every `./mvnw` call in CI also gets longer per-request retries through `MAVEN_ARGS`
  (`aether.transport.http.retryHandler.count=6`, `interval=10000`: waits of 10 s, 20 s … 60 s). Maven Resolver
  retries 429 by default, but only 3 times within 30 s, which a rate-limit window outlasts.

Trivy's secret scanner is **not** enabled on the repository, because Gitleaks already does that job;
it is enabled on the built images, which Gitleaks can't see. Trivy's IaC checks cover the two
Dockerfiles and the Terraform in `infra/`, so an insecure infrastructure change (a public database,
a missing WAF, an unencrypted state bucket) fails the pull request like a vulnerable dependency.
There is no Kubernetes or Helm in the repository.

### Security policy

| Finding | Initial enforcement |
|---|---|
| Secret in a new commit (any Gitleaks rule) | **Blocks** (`secrets` job). Gitleaks does not verify secrets against providers, so every match is treated as real until proven otherwise. |
| PR adds a dependency with a HIGH/CRITICAL advisory | **Blocks** (`dependency-review`, `fail-on-severity: high`) |
| Fixable HIGH/CRITICAL vulnerability, or HIGH/CRITICAL Dockerfile or Terraform misconfiguration, anywhere in the repo | **Blocks** (`trivy`), unless baselined in `.trivyignore.yaml` |
| Fixable HIGH/CRITICAL vulnerability or a secret in a built image | **Blocks** (`images`), unless baselined in `.trivyignore.yaml` |
| Image doesn't start or a smoke check fails | **Blocks** (`images`) |
| Unfixable HIGH/CRITICAL, all MEDIUM/LOW | Reported to Code scanning (weekly and after each push to `main`); not blocking |
| CodeQL alert, high or critical, introduced by the PR | **Blocks** (ruleset *Require code scanning results*); existing alerts don't |
| Other CodeQL alerts | Reported on the PR and in Code scanning |
| Workflow misconfiguration (zizmor) or broken workflow (actionlint) | **Blocks** (`workflows`) |

**Baselines are explicit and expire.**

- `.gitleaks.toml` allows two reviewed test fixtures. The JWT key is allowed only as that exact value in that one file; the password-policy test file is allowed by exact path.
- `.trivyignore.yaml` lists accepted vulnerabilities and misconfigurations, each with a statement naming the owner, the reason and the acceptance date, and an `expired_at` date. When it expires the PR gate fails again, so the finding must be fixed or re-justified in a reviewed PR.
- Both files are covered by CODEOWNERS.

Current baseline (2026-12-17):

| ID | Component | Status |
|---|---|---|
| AWS-0054 (CRITICAL) | Plain HTTP between CloudFront and the internal load balancer (`infra/modules/app/alb.tf`) | Accepted until **2027-05-23**: the load balancer has no public address and is reached through a CloudFront VPC origin; HTTPS on that hop needs a domain certificate |
| AWS-0104 (CRITICAL) | HTTPS (443) egress to any address from the ECS tasks | Accepted until **2027-05-23**: the tasks call AWS and cloud-provider APIs with changing addresses; VPC endpoints would cost ~$58/month and can't cover non-AWS APIs |

No `continue-on-error` is used anywhere.

### CodeQL

- Languages `java-kotlin` and `javascript-typescript`, both with **`build-mode: none`**: CodeQL reads the source directly, so the analysis job runs no project code and needs no Maven or npm build.
- Query suite `security-extended`, the same on every trigger, so PR and weekly results are comparable.
- **Enforced by the `protect-main` ruleset** (*Require code scanning results*: CodeQL, security alerts "High or higher", alerts "Errors"). GitHub blocks merges that introduce new high/critical alerts, without blocking on pre-existing ones. The workflow itself doesn't fail on findings; the ruleset decides.
- Don't enable CodeQL **default setup** in repository settings at the same time; it conflicts with this advanced-setup workflow.

### Scheduled security

`security-scheduled.yml`, Mondays 04:43 UTC. After every push to `main`, only `dependencies-full` runs, so
Code scanning shows the Trivy results of the current `main` and alerts close as soon as a fix is merged:

| Job | What it does |
|---|---|
| `secrets-full-history` | Gitleaks over every commit |
| `dependencies-full` | Trivy, all severities including unfixed, uploaded as SARIF to Code scanning (category `trivy-weekly`), then fails on fixable HIGH/CRITICAL so owners get a failed-run notification when a new CVE affects existing dependencies |
| `workflows-online` | zizmor with online audits (known-vulnerable actions, impostor commits) using the read-only job token |

`scorecard.yml`, Mondays 05:29 UTC and whenever branch protection changes: **OpenSSF Scorecard** checks the
repository's supply-chain practices (pinned dependencies, token permissions, branch protection, dangerous
workflow patterns, signed releases, and more), uploads each weakness to Code scanning (tool "Scorecard") and
publishes the score at `https://scorecard.dev/viewer/?uri=github.com/DevOps94-lk/cloudforge-platform`. Advisory: some checks
(Code-Review with one maintainer, Fuzzing, CII badge) can't score well for a solo project and are accepted.

## 6. Action and image pinning

**Actions are pinned to full commit SHAs**, from vendors only (GitHub, Docker, AWS, and OpenSSF for
Scorecard; no community actions), resolved from the GitHub API and following annotated tags down to the
commit. Current pins (2026-11-30, including Dependabot's updates):

| Action | Version | Commit |
|---|---|---|
| `actions/checkout` | v7.0.1 | `3d3c42e5aac5ba805825da76410c181273ba90b1` |
| `actions/setup-java` | v6.2.0 | `77dd5b2ce225ea11469928ac317850245a74ae78` |
| `actions/setup-node` | v7.1.0 | `949feb2413d6458794dcd2491c4babbbce0c15c1` |
| `actions/upload-artifact` | v7.0.2 | `cf430e030ddbb5b0abf93d22962f4752f3646cd9` |
| `actions/download-artifact` (publish: the run's tested images) | v8.0.2 | `9000827ccba6bdab643e8b6fd33ac0654aef8333` |
| `actions/cache` (`restore` in `setup-backend`, `save` in the backend job) | v6.1.0 | `55cc8345863c7cc4c66a329aec7e433d2d1c52a9` |
| `actions/attest` (publish: signed build provenance of pushed images) | v4.2.2 | `1e69f48acb82d1966a394da916b4c1698aa569d6` |
| `ossf/scorecard-action` (OpenSSF's official action; v2.5.0, not the 11-day-old v2.6.0) | v2.5.0 | `fa7117db83c52d787ae5a89f350999701505d78e` |
| `actions/dependency-review-action` | v5.0.0 | `a1d282b36b6f3519aa1f3fc636f609c47dddb294` |
| `github/codeql-action` (`init`, `analyze`, `upload-sarif`) | v4.39.3 | `33d7b85da1a04171e211befe2c739303b9a4c066` |
| `docker/setup-buildx-action` (Docker's official action) | v4.4.1 | `f87e5991a6d7451dcb8d9637bfbc97413f497069` |
| `docker/build-push-action` (Docker's official action; used build-only) | v7.4.0 | `c3c9e263c25d99ce0380d002d59b67737d91b0dc` |
| `aws-actions/configure-aws-credentials` (AWS's official action; publish and deploy only, OIDC) | v6.3.2 | `dc15517bef6b1d2dbba9c6871a971c61ecfbc08e` |

**Third-party scanners run as official container images pinned by digest**, not through third-party
actions:

| Image | Version | Digest (multi-arch index) |
|---|---|---|
| `ghcr.io/gitleaks/gitleaks` | v8.30.1 | `sha256:c00b6bd0aeb3071cbcb79009cb16a60dd9e0a7c60e2be9ab65d25e6bc8abbb7f` |
| `ghcr.io/aquasecurity/trivy` | 0.76.1 | `sha256:790fd66d1697395d8693d1acaa1ea702406a20f109b6fc7bac8db623eca6c06c` |
| `rhysd/actionlint` | 1.7.12 | `sha256:b1934ee5f1c509618f2508e6eb47ee0d3520686341fec936f3b79331f9315667` |
| `ghcr.io/zizmorcore/zizmor` | 1.32.0 | `sha256:3014cc8f68f663935f69b3c3e0e41f5ce102b268d97db13db0f62208747f860d` |

Why containers:

- **Supply chain.** In March 2026, 76 of 77 `aquasecurity/trivy-action` tags were force-pushed with an infostealer (CVE-2026-33634, in CISA's KEV catalog). An action runs inside the job with the job's token; a digest-pinned image runs isolated, mounted read-only, with no token, except the weekly online zizmor job, which gets a read-only one.
- **No licence dependency.** `gitleaks-action` needs a licence key for organization-owned repositories; the Gitleaks CLI doesn't.

### Updating pinned versions

- **Actions:** Dependabot (`github-actions` ecosystem, weekly, 7-day cooldown) opens PRs that update the SHA and the version comment. This table is a snapshot; the workflow files are the source of truth.
- **Scanner images:** Dependabot doesn't update `docker run` references inside workflows. Update them quarterly or when a scanner release matters. Change the tag and the digest together; get the digest with `docker buildx imagetools inspect <image>:<tag>` (first `Digest:` line).

## 7. Aggregate required check (`ci-required`)

Branch protection requires only `ci-required`. It runs with `if: always()`, so it reports a status
even when other jobs fail or are skipped, and a PR can never wait forever on a missing check.

Decision rules (tested against 13 scenarios before merging, see section 11):

| Job result | Outcome |
|---|---|
| `success` | ok |
| `skipped`, and skipping was expected | ok. Allowed only for `backend` (no backend/workflow change), `frontend` (no frontend/workflow change) `images` (neither changed) and `terraform` (no `infra/` or CI change). `security` and `workflows` must always succeed; inside `security`, `dependency-review` skips on pushes by design, which GitHub counts as success for the calling job. |
| `skipped` unexpectedly, e.g. backend changed but its job was skipped | **fail** |
| `failure` or `cancelled` | **fail** |
| `changes` itself failed | **fail** (the stacks are then skipped, and that skip doesn't count as intended) |

Path-based skipping is therefore safe: a docs-only PR (or merge) skips both stacks and passes; a PR touching
`backend/` cannot pass without the backend job succeeding; a change to any workflow runs both stacks.

## 8. Main branch build

On every push to `main` that changes the application or CI (see [Trigger conditions](#trigger-conditions)), all jobs run, and:

| Artifact | Contents | Retention |
|---|---|---|
| `backend-jar-<sha>` | Spring Boot jar + `build-info.json` | 30 days |
| `frontend-dist-<sha>` | Production bundle + `build-info.json` | 30 days |
| `backend-image-<sha>`, `frontend-image-<sha>` | The tested production image (`docker save` tar; `docker load -i image.tar`) | 7 days |
| `backend-image-sbom-<sha>`, `frontend-image-sbom-<sha>` | CycloneDX SBOM of each image (also on PRs) | 30 days |
| `backend-test-reports-<sha>`, `frontend-test-report-<sha>` | JUnit XML | 14 days |

`build-info.json` records the component, commit SHA, ref, run ID, build time and toolchain version.
When `CD_STAGING_ENABLED` is `true`, `publish` then pushes the two tested images to ECR as
`:<commit-sha>` and signs their provenance, and `deploy-staging` deploys their verified digests to staging. Production is promoted by hand; see
[CD-ARCHITECTURE.md](CD-ARCHITECTURE.md).

## 9. Branch protection recommendations

Configure in **Settings → Rules → Rulesets** (or branch protection) for `main`. CI doesn't change these settings.
In place (ruleset `protect-main`): pull request required (0 approvals while one person works on the
repository), `ci-required` with up-to-date branches, code scanning results, no force pushes or deletions.
Recommended once there are more contributors:

1. Require a pull request before merging; at least 1 approval; dismiss stale approvals on new commits.
2. Require review from Code Owners. With `CODEOWNERS`, changes to `.github/` and the scanner baselines need the owner's approval.
3. Require status checks: **`ci-required`** only, with "Require branches to be up to date before merging".
4. Block force pushes and deletions.
5. *Require code scanning results*, CodeQL, security alerts "High or higher" (in place).
6. Enable in **Settings → Code security**: Dependency graph (required by dependency review), Dependabot alerts, Dependabot security updates, Secret scanning and Push protection.
7. **Settings → Actions → General:** workflow permissions "Read repository contents"; don't allow Actions to create or approve pull requests; for fork PRs, require approval for first-time contributors.

## 10. Secrets and permissions

- **No secrets are stored for any workflow.** The credentials are the automatic, short-lived `GITHUB_TOKEN`
  and, in the publish and deploy jobs only, 1-hour AWS credentials obtained through OIDC.
- `permissions: {}` at workflow level; every job declares the minimum: `contents: read`, plus `security-events: write` only for the jobs that upload to Code scanning `id-token: write` only for `publish`, `deploy-staging` and the jobs they call, `attestations: write` only for `publish` (signing) and `attestations: read` only for `deploy-staging`. `ci-required` has no permissions.
- `actions/checkout` always uses `persist-credentials: false`, so the token isn't left in `.git/config` for later steps.
- Event data (branch names, SHAs) reaches scripts only through `env:`, never by `${{ }}` interpolation inside `run:`, which prevents script injection.
- `pull_request` (not `pull_request_target`): fork PRs run with a read-only token and no secrets.
- The test and scan jobs have no cloud access at all: tests use Testcontainers and scripted provider fakes.
- The publish and deploy jobs assume an IAM role through OIDC (publish uses the staging role, with `deployment: false`). The role trusts only this repository *and* the matching
  GitHub environment (`repo:DevOps94-lk@207823658/cloudforge-platform@1496546530:environment:<env>`), so it gets AWS credentials only after
  that environment's protection rules (e.g. production's required reviewer) have passed. Its permissions:
  push/pull the two ECR repositories (staging only), register and tag task definitions, update its own two ECS services. GCP and
  Kubernetes credentials don't exist in CI.

## 11. Running the checks locally

```bash
# Backend: same command as CI (needs JDK 21 and Docker running for the *IT tests)
cd backend && ./mvnw -B -ntp verify        # ./mvnw test for unit tests only, no Docker

# Frontend: same steps as CI (Node 22)
cd frontend && npm ci && npm run typecheck && npm run lint && npm run test:run && npm run build
#   or simply: npm run check

# Security (from the repository root, Docker running)
docker run --rm -v "$PWD:/repo:ro" \
  -e GIT_CONFIG_COUNT=1 -e GIT_CONFIG_KEY_0=safe.directory -e GIT_CONFIG_VALUE_0=/repo \
  ghcr.io/gitleaks/gitleaks:v8.30.1 git /repo --config /repo/.gitleaks.toml --redact
(cd backend && ./mvnw -B -ntp test-compile)
docker run --rm -v "$PWD:/repo:ro" -v "$HOME/.m2/repository:/root/.m2/repository:ro" -w /repo \
  ghcr.io/aquasecurity/trivy:0.76.1 fs --scanners vuln,misconfig --severity HIGH,CRITICAL \
  --ignore-unfixed --offline-scan --skip-dirs frontend/node_modules --skip-dirs backend/target \
  --ignorefile .trivyignore.yaml --exit-code 1 .
docker run --rm -v "$PWD:/repo:ro" -w /repo rhysd/actionlint:1.7.12
docker run --rm -v "$PWD:/repo:ro" -w /repo ghcr.io/zizmorcore/zizmor:1.32.0 --offline .github/workflows
shellcheck -x .github/scripts/*.sh .github/scripts/lib/*.sh .github/scripts/tests/*.sh
.github/scripts/tests/run-tests.sh   # deploy/publish scripts against mocked aws, docker, gh (needs jq)

# Terraform (no backend, no AWS credentials): same as the terraform job
terraform fmt -check -recursive infra
for d in bootstrap global envs/staging envs/production; do
  (cd infra/$d && terraform init -backend=false -input=false -lockfile=readonly && terraform validate)
done

# Production images: build, scan, smoke test (same scripts as CI)
docker build -t cloudforge-backend:local backend
docker build -t cloudforge-frontend:local frontend
docker save -o /tmp/backend.tar cloudforge-backend:local
docker run --rm -v /tmp:/work:ro -v "$PWD:/repo:ro" -w /repo ghcr.io/aquasecurity/trivy:0.76.1 \
  image --input /work/backend.tar --scanners vuln,secret --severity HIGH,CRITICAL --ignore-unfixed \
  --ignorefile .trivyignore.yaml --exit-code 1
.github/scripts/smoke-test-backend-image.sh cloudforge-backend:local
.github/scripts/smoke-test-frontend-image.sh cloudforge-frontend:local
```

On Windows Git Bash, prefix the `docker run` commands with `MSYS_NO_PATHCONV=1`. Locally, `--skip-dirs`
keeps Trivy out of `node_modules` and `target`, which a CI checkout doesn't have; scanning them makes
the Dockerfile analysis time out.

### Committing from Windows: keep `mvnw` executable

With Git's Windows default `core.filemode=false`, `backend/mvnw` is committed as `100644`, and CI fails
at `./mvnw` with "Permission denied". Mark it executable in the index once (line endings are already
handled by `backend/.gitattributes`):

```bash
git add backend/mvnw
git update-index --chmod=+x backend/mvnw
git ls-files -s backend/mvnw      # must show 100755
```

## 12. Investigating failures

| Failing job | Where to look | Typical fix |
|---|---|---|
| `ci-required` | its log lists each job with its result | open the job marked ❌; `ci-required` never fails on its own |
| `backend` | log, then artifact `backend-test-reports-<sha>` (surefire = unit, failsafe = IT) | run `./mvnw verify` locally; Testcontainers errors usually mean the IT can't start PostgreSQL |
| `frontend` | the failing step (typecheck/lint/tests/build); artifact `frontend-test-report-<sha>` | run the same `npm run …` locally |
| `secrets` | log shows file, line, rule (value redacted) | remove the secret, **rotate it** (it's in history), rewrite the commit if not yet merged; a false positive gets a narrow, reviewed entry in `.gitleaks.toml`. "Secret scan did not run" means git refused the repository or the range was wrong: a broken scan, not a clean one |
| `backend` fails at `./mvnw` with "Permission denied" | `git ls-files -s backend/mvnw` | committed without the executable bit; see "Committing from Windows" in section 11 |
| `dependency-review` | job summary lists the package and advisory | use the patched version shown |
| `trivy` | table of CVEs or Dockerfile findings | upgrade the dependency, or add a justified, expiring entry to `.trivyignore.yaml` |
| `images` | the failing step: build (Dockerfile), scan (table of packages), smoke test (the ❌ check, with the container log printed below it); the SBOM artifact lists every package | build and run the image locally (section 11); for OS packages, a newer base image or the build-time upgrade; for a smoke check, the container log usually names the cause |
| `workflows` | annotations on the workflow file | fix syntax (actionlint) or the security issue (zizmor explains each audit) |
| CodeQL | Security → Code scanning, or the PR's annotations | fix, or dismiss with a reason (false positive / used in tests) |

## 13. Current limitations

- **The publish and deployment path is unproven** until the AWS staging environment exists: `publish` and `deploy-staging` are off (`CD_STAGING_ENABLED` unset). `_publish.yml`, `deploy.yml` and their scripts have passed actionlint, ShellCheck, zizmor and the mocked script tests, but have not run against AWS or GitHub's attestation service yet (open points: [CD-ARCHITECTURE.md](CD-ARCHITECTURE.md#not-yet-proven)).
- **`queue` is ignored by actionlint** in `deploy.yml` (`.github/actionlint.yaml`): actionlint 1.7.12 doesn't know the key yet.
- **zizmor's `self-repository` finding is suppressed** on the one local reusable-workflow call: GitHub's newer `$/` syntax isn't understood by actionlint 1.7.12 yet. Switch when it is.
- **Dependency Review sees Maven direct dependencies only.** GitHub reads `pom.xml` statically. Transitive Maven vulnerabilities are caught by Trivy instead.
- **Scanner image digests aren't updated by Dependabot** (see section 6).
- **Trivy downloads its vulnerability database on every run** (~10–20 s) from GHCR; a GHCR outage fails the job, which is visible, not silent.
- **No formatting or coverage gate** (no formatter or coverage tool configured yet).
- **Gitleaks matches patterns; it doesn't verify** whether a secret is live. A false positive needs a reviewed allowlist entry.

Measured on GitHub-hosted runners (`main`, commit `81c0094`, 2026-11-24, warm caches):

| Job | Time |
|---|---|
| Image (backend): build, SBOM, scan, smoke test | 139 s |
| Backend (`./mvnw verify`, 207 unit + 84 integration tests) | 95 s |
| Frontend (typecheck, lint, tests, build) | 56 s |
| Image (frontend) | 45 s |
| Trivy (resolve + scan) | 30 s |
| Gitleaks, workflow lint, change detection | 10–16 s each |
| CodeQL (separate workflow): Java / TypeScript | 180 s / 53 s |

All jobs run in parallel, so a pull request's CI finishes in about 2.5 minutes, set by the backend
image job, and CodeQL in about 3 minutes. A cold cache (any `pom.xml` change) adds the Maven download.

## 14. Future improvements

1. **Formatter checks:** Spotless (Java) and Prettier (frontend) in one dedicated reformatting PR, then a `--check` step.
2. **Coverage:** JaCoCo + Vitest coverage published as artifacts; a threshold on *new* code once a baseline exists.
3. **Maven dependency submission**, so Dependency Review also sees transitive Maven dependencies.
4. **Merge queue** (`merge_group` trigger) once several people merge concurrently.
5. **SBOM attestation:** the publish job signs build provenance; attesting the CycloneDX SBOM the images job already produces (`actions/attest` with `sbom-path`) would make it verifiable too.
6. **Multi-arch images** (`linux/arm64`) if a deployment target needs them; CI builds `linux/amd64` only.
