# CloudForge CD architecture

How a merged commit reaches staging and production. CI (build, test, scan, images) is described in
[CI-ARCHITECTURE.md](CI-ARCHITECTURE.md). The AWS side is described in [infra/README.md](../../infra/README.md),
and why it looks this way in [deployment-architecture.md](../operations/deployment-architecture.md).

```
merge to main (application or CI change; docs/Terraform-only merges publish and deploy nothing)
   └─► CI run (ci.yml): tests, scans, images built + smoke-tested ─► ci-required ✅
          └─► publish (_publish.yml)                       trusted: only push to main, after ci-required
          │      push the run's tested images to ECR as :<commit-sha>
          │      check the registry manifest is exactly the tested image
          │      sign SLSA build provenance for both manifest digests (Sigstore, keyless)
          │      verify it exactly as a deployment will
          └─► deploy-staging (deploy.yml)                  never pushes, never signs
                 resolve :<commit-sha> to digests once, verify provenance of those digests
                 blue/green: backend, then frontend, pinned @sha256:<digest>
                 during the bake: release check through CloudFront (this commit answered, page +
                 bundle load, test user signs in); then both bakes end and the digests are confirmed

Actions → Deploy → Run workflow (environment: production, image_tag: <sha staging runs>)
   └─► "production" environment approval (required reviewer) ─► verify provenance ─► same rollout, same digests
```

## Principles

| Principle | How |
|---|---|
| **Build once, promote** | Staging gets the images the CI run built and smoke-tested, loaded from the run's artifacts, not rebuilt. Production deploys the same digests. ECR tags are immutable, so a SHA can't be overwritten. |
| **Continuous delivery, not deployment** | Staging is automatic. Production needs one click plus an approval, which the study's evidence (and AWS's definition) recommends at this size. |
| **No stored cloud credentials** | OIDC: the job gets 1-hour credentials for the environment's deploy role. That role trusts only `repo:DevOps94-lk@207823658/cloudforge-platform@1496546530:environment:<env>`, so a job gets AWS access only after the environment's protection rules pass. |
| **Least privilege** | The deploy role can push or pull two ECR repositories, register and tag task definitions, update its own two services, follow and stop their deployments, and pass its two task roles to ECS. Production's role can't push images at all. Pull requests get no AWS, signing or attestation permission. |
| **Only CI-built images run** | Provenance is signed in `_publish.yml`, which runs only for pushes to `main` after every required check. Every deployment (staging, production, rollback) verifies it first, and verification accepts only provenance signed by `_publish.yml`, for `refs/heads/main`, at the exact commit being deployed, on a GitHub-hosted runner, naming `cloudforge-<component>` with the exact digest. `deploy.yml` can verify but can't produce acceptable provenance. No signing key exists to leak. |
| **Deploy what was verified** | The tag is resolved to a digest once; that digest is verified and written into the task definition (`…/cloudforge-backend@sha256:…`). A tag can't move between verification and deployment. |
| **Fail closed** | A missing image, an unverifiable image, any unexpected AWS error, or an unexpected task definition stops the run with the reason. "Image not found" is the only ECR error treated as "not there yet". |
| **Fail safe** | Blue/green: the new version (green) starts next to the running one (blue), and blue keeps its tasks until the bake time is over. A 5xx alarm or a failed release check during the bake moves traffic back to blue in seconds. `ecs-deploy.sh` also puts back any service it already updated, and fails the run. |
| **One deployment at a time** | Per-environment queue: deployments wait and never interrupt each other (see [Concurrency](#concurrency)). |

## Publish

`_publish.yml`, called by `ci.yml` (job `publish`) only when **all** of these hold: push to `main`,
`ci-required` passed, the repository variable `CD_STAGING_ENABLED` is `true`, and the commit changed an
image (both images are then built). It uses the **staging** environment with `deployment: false`: it needs
the staging deploy role (the only role that may push to ECR) and the environment's protection, but it is not
a deployment, so no deployment record is created.

1. **Download** the image tars `_images.yml` uploaded in this run (`*-image-<sha>`). `download-artifact`
   fails on a digest mismatch.
2. **Push** (`ecr-push-images.sh`), for each component:
   - **Tag does not exist:** `docker load`, check the image's `org.opencontainers.image.revision` label is the
     commit, push as `cloudforge-<component>:<sha>`, then check the registry manifest (or, for an index, one
     of its manifests) is the exact image that was smoke-tested. Its digest goes into the list to sign.
   - **Tag already exists** (a re-run): reuse verified provenance. If signing was interrupted, independently push the tested artifact with a fresh retry tag. Sign only if the top-level registry manifest digest exactly matches the immutable commit tag.
   - **Any other ECR error** (permissions, throttling, network): fails with AWS's message. It is never
     mistaken for "image not found".
3. **Sign** (`actions/attest`): one SLSA build provenance attestation over the digests pushed by this run,
   stored in GitHub's attestation store and the public Sigstore transparency log. The subject names are
   `cloudforge-<component>` (no registry host, so the AWS account ID isn't published). Skipped when every
   image was reused (they are already signed).
4. **Verify** (`verify-image-provenance.sh`), exactly as a deployment does. Its outputs are the verified
   digests.

## Provenance verification

`verify-image-provenance.sh <sha>` (every deployment, and the end of publish) resolves each
`cloudforge-<component>:<sha>` to its manifest digest once, then runs (see `lib/ecr.sh`):

```bash
gh attestation verify oci://<registry>/cloudforge-backend@sha256:<digest> \
  --repo DevOps94-lk/cloudforge-platform \
  --signer-workflow DevOps94-lk/cloudforge-platform/.github/workflows/_publish.yml \
  --source-ref refs/heads/main \
  --source-digest <sha> \
  --deny-self-hosted-runners \
  --format json
```

and requires a verified subject named `cloudforge-<component>` whose sha256 is that digest. To check an
image yourself:

```bash
aws ecr get-login-password | docker login --username AWS --password-stdin <account>.dkr.ecr.ap-south-1.amazonaws.com
digest=$(aws ecr describe-images --repository-name cloudforge-backend --image-ids imageTag=<sha> \
  --query 'imageDetails[0].imageDigest' --output text)
gh attestation verify "oci://<account>.dkr.ecr.ap-south-1.amazonaws.com/cloudforge-backend@$digest" \
  --repo DevOps94-lk/cloudforge-platform \
  --signer-workflow DevOps94-lk/cloudforge-platform/.github/workflows/_publish.yml \
  --source-ref refs/heads/main --source-digest <sha>
```

Images signed before this design (by `deploy.yml`) don't verify any more and can't be deployed. None
existed when it was introduced (staging had been destroyed).

## The deployment, step by step

`deploy.yml`, job `deploy`. Each step is a script in `.github/scripts/` (or one pinned action), so it can be
read and run on its own.

1. **AWS credentials** (OIDC) for the environment's deploy role; `allowed-account-ids` refuses any other account.
2. **Verify** (above). Outputs the two verified digests.
3. **Deploy** (`ecs-deploy.sh <environment> <sha>`, with the verified digests). It validates the environment
   name, the full 40-character SHA and both digests (manual runs take free text, so nothing reaches a command
   unchecked), and that `APP_URL` is set (every environment). Both services use **ECS native blue/green**
   (no CodeDeploy). *Blue* is the revision serving now, *green* the new one. Each service has two target
   groups (`<name>-be` / `<name>-be-green`, `<name>-fe` / `<name>-fe-green`) and ECS **alternates** them:
   after a release the live version may be in either one, so the names don't say which version is live.
   0. **Preflight, before any change.** Both services exist, are `ACTIVE`, use `BLUE_GREEN`, and have their
      deployment alarm with rollback enabled. No deployment alarm is already in `ALARM`: ECS ignores alarms
      that are firing when a deployment starts, so that release would have no automatic rollback. (A manual
      run can override this with `ignore_active_alarms`, only to ship a fix.) The bake time must fit the
      time budget (below). Each service has a `DesiredCount` tag (the task count Terraform wants). No
      deployment of **another** version is still running (an interrupted run's leftover): starting a
      second one on top would lose the revision to roll back to, so the run stops and says to wait.
   1. For backend, then frontend:
      1. Record the service's current task definition (for rollback).
      2. Read the family's latest task definition with its tags; Terraform owns everything except the image.
         It must have exactly one container, named after the component.
      3. Register a new revision with only the image changed, to `…/cloudforge-<component>@sha256:<digest>`,
         keeping the tags (except AWS-reserved `aws:*`). Check the registered revision really has that image.
      4. Update the service, with `--desired-count` from the `DesiredCount` tag when the service runs a
         different number of tasks. ECS starts green tasks in whichever target group is idle, waits until
         they are healthy, then moves the ALB listener rule's weights from blue's group to green's
         (100/0 → 0/100).
         - **First release of a new environment:** Terraform created the service with 0 tasks and a
           placeholder image, so this deployment scales it from 0 to `DesiredCount`. If it fails, rollback
           sets the service back to 0 tasks (the placeholder revision can never start, so it is not
           redeployed) and waits until ECS reports 0 running and 0 pending tasks; tasks that don't stop
           within the recovery time make the rollback "incomplete", with the manual step. A service with 0 tasks never counts as "already live" on a retry, and a release
           that ends with 0 tasks fails.
      5. The script follows that one *service deployment* (`describe-service-deployments`) until production
         traffic is on green. Blue's tasks keep running.
      - **Retry** (after a cancelled or failed attempt): if an attempt of **this** release is still
        deploying, the re-run follows that deployment to the end instead of starting another, in manual
        runs (production) too. Only such an unfinished deployment is the run's own: one that had already
        finished when the run started (this commit was released earlier) is reported "already live" and
        never rolled back by it. Automatic runs also skip a service that already runs this image. (A manual
        run of a commit that is already live and finished deploys it again: that is how a Terraform
        task-definition change is rolled out.) A release is
        never reported done (and staging never writes its receipt) while ECS could still roll it back.
        If that deployment must be rolled back, the run asks ECS what it replaced: the deployment's
        `sourceServiceRevisions` → `describe-service-revisions` → task definition. It then rolls back
        like its own deployment; a source running Terraform's placeholder image was a first release, so
        that goes back to 0 tasks. (The source's task count can't be used: after the bake ECS reports
        it as 0, checked on real staging.)
   2. **Release check, during the bake.** Through CloudFront, like a user (up to 6 tries):
      - `/` is HTML and the JavaScript bundle it references loads with a JavaScript content type.
      - `/version.json` (frontend) and `/api/version` (backend) both report **this commit**. This proves the
        new version answered: a 200 alone proves nothing, because nginx answers unknown paths with the page.
      - An anonymous `/api/users/me` gets 401.
      - The **smoke-test user** signs in and `/api/users/me` returns that user, which exercises the backend
        and the database. The password and the session token never reach a command line or the log.
   3. **End-to-end journeys, during the bake** (environment variable `E2E_SUITE`: optional for staging,
      **required as `limited` for production**; the script refuses `full` there before any change). Playwright
      ([e2e/](../../e2e/README.md)) drives a real browser and the API through CloudFront, with no AWS
      credentials, for at most `DEPLOY_E2E_TIMEOUT` (600 s):
      - `limited` (production): read-only. The smoke-test user signs in on the page, the main screens load,
        and the API answers for that user (an admin endpoint refuses it).
      - `full` (staging): the above, plus a whole request: an engineer asks for a Kubernetes namespace, can't
        approve it, the manager approves it in the UI, the staging-only mock worker provisions it, the audit
        trail and the engineer's notification show it. Each run creates one small request; nothing touches
        a real cloud.
      - A failing or hanging journey counts like a failed release check: traffic goes back to blue. Failure
        screenshots are uploaded (no traces: they would record the typed passwords).
   4. **Bake.** For `deployment_bake_time_minutes` (Terraform, default 10) ECS keeps blue ready. If the
      component's 5xx alarm (`<name>-<component>-deployment-5xx`, more than 5 target 5xx per minute for 2
      minutes) fires, ECS moves traffic back to blue by itself. The script waits until both deployments are
      `SUCCESSFUL`; only then are the blue tasks stopped.
   5. **Running images.** After both bakes, each service must run exactly the verified digest before the
      release counts (and before staging records it for production). The script checks the real tasks,
      not only the service's settings (up to 2 minutes): running count = desired and 0 pending;
      `list-tasks` + `describe-tasks`: each task is RUNNING on the verified task definition and its
      container reports the verified `imageDigest`; `elbv2 describe-target-health`: each task's IP is a
      **healthy** target of the service's target group. Otherwise the run fails and rolls back. Deploy role:
      `ecs:DescribeTasks` on `task/<cluster>/*`, `ecs:ListTasks` with the `ecs:cluster` condition, and
      `elasticloadbalancing:DescribeTargetHealth` (no resource scope exists for it; read-only).
   - Backend goes first, so a new frontend never calls an older API.
   - Failures: ECS rolled back, `ROLLBACK_FAILED`, no traffic shift within `DEPLOY_ROLLOUT_TIMEOUT` (900 s),
     the bake not ending within bake time + that timeout, 3 consecutive AWS errors, a failed release check or
     end-to-end journey, or an unexpected running image.
   - **On any failure** every updated service goes back to blue, newest first, and the run fails. Each
     recovery is followed to the end and the service's running revision is checked. See [Recovery](#recovery).
   - **Time budget.** The deploy role's session lasts 60 minutes. The script may use 50 of them
     (`DEPLOY_TIME_BUDGET`) and keeps the last 15 of those for recovery (`DEPLOY_RECOVERY_RESERVE`): moving
     forward stops in time to move back. Terraform allows a bake time of 5–15 minutes; preflight refuses one
     that cannot fit.

**Database migrations run when the backend starts.** With blue/green, green migrates the shared database
while blue is still serving, and blue keeps serving if green is rolled back. So every migration must be
backward compatible (expand/contract): add first, stop using in a later release, remove in a release after
that. Never drop or rename a column in the release that stops using it.

CI enforces this (`Backend / Migration safety`, [`check_migrations.py`](../../.github/scripts/check_migrations.py)):
a new migration that drops, renames or retypes a table or column, sets `NOT NULL`, adds a `NOT NULL` column
without a `DEFAULT`, or truncates fails the pull request, and so does editing or deleting an existing
migration. A deliberate contract step (in a release after the one that stopped using the column) declares
itself with a comment line, which reviewers see in the diff and which turns the error into a warning:
`-- migration-safety: contract <why the previous version no longer needs it>`.

The same job checks **locks**: a correct migration can still freeze the previous version, which serves all
traffic while the new backend migrates at startup. An added migration that touches a table it did not
create must start with `SET LOCAL lock_timeout = '5s'`, a value above 0 and at most 10s (Flyway runs each migration in one transaction, so
`LOCAL` ends with it; a plain `SET` would stay on the application's pooled connection). Without it, a DDL
statement queued behind a long query makes every later query on that table queue behind it. A lock
timeout fails the migration instead: the new tasks don't start, ECS rolls back, and the release is retried
later. The job also refuses FOREIGN KEY / CHECK constraints without `NOT VALID` (validate in a later
migration), a new column whose default is computed per row (`gen_random_uuid()`, `random()`,
`clock_timestamp()`, `nextval`, SERIAL, `GENERATED … STORED`), and `VACUUM FULL`, `CLUSTER`, non-concurrent
`REINDEX`. `DROP INDEX` / `ALTER INDEX` (not concurrent), `LOCK TABLE` and `REFRESH MATERIALIZED VIEW` also
need the lock timeout. Warnings only: `CREATE INDEX` without `CONCURRENTLY` on an existing table, a
non-concurrent refresh, a `DO` block (not checked inside), and `UPDATE`/`DELETE` without `WHERE`. A deliberate exception:
`-- migration-safety: lock <why it is acceptable>`.

After both services finished (bake time over), the release check passed **with the signed-in smoke-test user**, and the **full** end-to-end journeys passed (`E2E_SUITE=full`; the read-only `limited` suite or no journeys do not qualify), the staging role writes a create-only SSM parameter at /cloudforge/staging/releases/<sha> containing both verified digests and the marker `signed-in`. Superseded runs skip this step, and so does a run without the smoke-test user or without the full journeys (its summary says the release cannot be promoted). So on a new staging, the first release (before the E2E accounts exist) is not promotable: create the accounts, set `E2E_SUITE=full`, then deploy again. Receipts written before this rule lack the marker and no longer qualify. Production checks that exact pair before updating ECS, including on rollback. Previously published releases must successfully run through staging once to qualify. Apply the global and both environment Terraform roots before enabling the updated pipeline. Parameter Store consumes one standard parameter per staged commit.

The job summary lists every service with its deployed SHA and digest.

**Production requests start with a release summary** (job `Release summary`, [`release-summary.sh`](../../.github/scripts/release-summary.sh)),
which runs without AWS access before the approval, so the reviewer sees it while the deploy job waits:
the commit, that it is on `main`, the successful staging deployment of it (with a link), and how it
relates to what production runs now: the first release, a re-run, moving forward (with the commits), or a
**rollback** to an older commit (also a warning annotation). A commit that is not on `main` or that staging
never deployed successfully stops the run before anyone is asked to approve.

**CI says when nothing is deployed.** A push to `main` that publishes nothing (CD switched off, or only
docs or Terraform changed) still shows "Success". `ci-required` then adds a notice with the reason and the
values the run saw, so a missing deployment is never silent.

### Automatic and manual mode

- **Automatic** (staging, called by CI): if the environment already runs this commit, nothing is done. If it
  runs a **newer** commit of `main` (this one is its ancestor), the deployment is skipped as superseded, so
  a delayed run can never move staging backwards.
- **Manual** (Actions → Deploy → Run workflow): deploys exactly the SHA given, older or not. This is how
  production is promoted and how a rollback is done.

## Concurrency

| Workflow | Group | Behaviour |
|---|---|---|
| `ci.yml` (pull request) | `ci-pr-<number>` | A new commit cancels that PR's previous run |
| `ci.yml` (push to `main`, manual) | `ci-run-<run id>` | Never cancelled or replaced: every merged commit is validated and published |
| `deploy.yml` | `deploy-<environment>` | `cancel-in-progress: false`, `queue: max`: deployments run one at a time in order (up to 100 waiting); none is interrupted or dropped. The job may take up to 75 minutes, since each deployment waits out its bake time |

Without `queue: max`, GitHub keeps only one pending run per group and cancels the older pending one. With
three quick merges, the middle deployment would vanish (shown as cancelled). With the queue they all run in
order, and automatic mode skips any that has become older than what staging runs.

## Recovery

| Situation | What happens / what to do |
|---|---|
| Green tasks never become healthy | Traffic never leaves blue. ECS stops the deployment (or the script does after the timeout); any service already updated (e.g. backend when frontend fails) goes back to blue and the run is red |
| 5xx alarm during the bake | ECS moves traffic back to blue by itself. The script puts back the other service too, and the run is red |
| Release check fails during the bake (wrong version answered, page or bundle broken, test user can't sign in) | The script stops both deployments with `stop-service-deployment --stop-type ROLLBACK`: traffic returns to blue, which is still running |
| An end-to-end journey fails or hangs during the bake | Same as a failed release check. Download the `e2e-<environment>-<sha>` artifact for the screenshots. If the test itself is wrong (not the release), fix the test; to ship in the meantime, clear `E2E_SUITE` for that environment |
| Deployment already finished, then something fails | (e.g. the frontend fails after the backend has baked) The finished service is updated back to its recorded task definition — a new blue/green deployment, followed to the end; then the script checks the service really runs that revision |
| A retry finds a deployment an earlier attempt started | Followed to the end. If ECS rolls it back, the run is red. If it had already finished and something else fails, the revision it replaced comes from ECS (the deployment's source service revision) and is redeployed. Only if ECS names no single source revision does the run say so, and the service must be restored by hand |
| A deployment alarm is already firing | Preflight refuses, nothing changes. Fix the cause; to ship the fix itself, run Deploy manually with `ignore_active_alarms` (no alarm rollback for that one deployment) |
| Credentials about to expire | Forward waits stop 15 minutes early so recovery can still run. If recovery cannot finish either, the run names each service whose rollback is incomplete |
| Timeout or AWS keeps failing | Same: updated services go back to blue, the run is red with the reason |
| A restore itself fails (`ROLLBACK_FAILED`) | The run says which service and which task definition to restore. Run Deploy manually with the previous commit, or check the deployment in the ECS console (service → Deployments) |
| Healthy but wrong (a bug) | Actions → **Deploy** → Run workflow, same environment, the **previous** commit SHA (the job summary of the previous run shows it). Manual mode deploys it even though it is older |
| Database migration involved | **Not rolled back.** Going back to blue leaves migrations applied (the run warns about this). This is only safe because migrations follow expand/contract (see above) |

ECR automatically expires only untagged images. Tagged releases remain available to running tasks and rollbacks, so registry storage grows with releases.

## One-time GitHub setup (after the AWS infrastructure exists)

1. **Settings → Environments → New environment `staging`:**
   - Variables:
     - `AWS_DEPLOY_ROLE_ARN`: Terraform output `deploy_role_arn` of `infra/envs/staging`
     - `APP_URL`: Terraform output `url`, without a trailing slash
     - `SMOKE_TEST_EMAIL`: the smoke-test user (below)
   - Secret (an environment **secret**, not a variable): `SMOKE_TEST_PASSWORD`: that user's password.
     Optional for staging, but a staging run without it skips the signed-in check and so records no receipt:
     that release cannot be promoted. **Required for production.**
   - End-to-end journeys (optional; see [e2e/README.md](../../e2e/README.md) to create the accounts first):
     variables `E2E_SUITE` = `full`, `E2E_ENGINEER_EMAIL`, `E2E_MANAGER_EMAIL`; secrets
     `E2E_ENGINEER_PASSWORD`, `E2E_MANAGER_PASSWORD`. Without `E2E_SUITE` the deploy skips them, but then
     records no receipt: only a staging release that passed the **full** journeys can be promoted.
   - Deployment branches: **Selected branches → `main`**. This also protects publishing, which uses this
     environment.
2. **Environment `production`:** the same variables from `infra/envs/production`, with `E2E_SUITE` =
   `limited` (**required**: a production deploy without it, or with `full`, is refused; it needs only the
   smoke-test user), plus:
   - **Required reviewers:** yourself. Keep "prevent self-review" off while you work alone.
   - Deployment branches: **`main`** only.
3. **Settings → Secrets and variables → Actions → Variables (repository):**
   - `AWS_ACCOUNT_ID`: the 12-digit account. The deploy refuses any other account.
   - `AWS_REGION`: `ap-south-1`. Optional, since that's the default.
   - `CD_STAGING_ENABLED`: `true`. Turns on publishing and the automatic staging deployment. Until then CI
     never touches AWS.

**Smoke-test user**, once per environment: set `smoke_test_email` in the environment's
`terraform.tfvars` (for example `smoke-staging@…`). Terraform generates its password into Secrets Manager
(output `smoke_test_secret_name`), and the backend creates the user, with only the `ENGINEER` role, no team
and no manager, when it first starts on the new database. It exists before the first release's signed-in
check, although the environment ran nothing before. Copy the password into `SMOKE_TEST_PASSWORD`. An
existing account is never changed: to rotate, change the password in the app and update the secret.
The release check only signs in and reads its own profile.

Apart from `SMOKE_TEST_PASSWORD` and the E2E passwords, none of these are secrets: role ARNs, URLs and account IDs aren't credentials. No AWS secret is stored in GitHub at all.

## Not yet proven

Proven by the first real staging deployment (rolling strategy, before blue/green): the OIDC subject of the
publish job, `gh attestation verify` on an `oci://…@sha256:` ECR reference with `GITHUB_TOKEN`,
`register-task-definition` with tags, and the staging receipt.

The **blue/green** changes have passed `terraform validate`, actionlint, ShellCheck, zizmor and the mocked
script tests (`.github/scripts/tests/run-tests.sh`), but have **not run against AWS yet**. Check on the first
real blue/green deployment:

- The deploy role can call `ecs:DescribeServiceDeployments` and `ecs:StopServiceDeployment` with its scope
  (the two services and their `service-deployment/<cluster>/<service>/*` ARNs, as AWS documents both as
  required), `ecs:DescribeServiceRevisions` (the services and their `service-revision/<cluster>/<service>/*`
  ARNs), and `cloudwatch:DescribeAlarms` scoped to the two deployment alarms.
- The deploy role can call `ecs:ListTasks`, `ecs:DescribeTasks` and `elasticloadbalancing:DescribeTargetHealth`
  with its scope, and real tasks report `imageDigest` and their IP as expected (only mocked so far).
- Checked read-only on real staging: a finished service deployment lists one `sourceServiceRevisions`
  entry, and `describe-service-revisions` returns its task definition. Not yet run: the whole retry
  rollback with the deploy role's own permissions.
- `/api/version` and `/version.json` report the commit in the real images (`REVISION` build argument), and
  the smoke-test user's sign-in works through CloudFront.
- Target groups alternate correctly over two releases in a row (A → B → C), with a `terraform plan` between.
- The deployment circuit breaker is accepted together with `BLUE_GREEN`.
- `terraform plan` right after a deployment shows no drift on the services' `load_balancer` blocks or on the
  listener rules (rule actions are ignored on purpose, because ECS changes the weights).
- The 5xx alarm rolls a deployment back (try once on staging with a deliberately broken release).
- The end-to-end journeys pass against real staging (the page selectors and the mock provisioning worker,
  which arrives with the first deploy after `terraform apply`), and a failing journey rolls back.
- Migrating an existing rolling service in place. Staging is rebuilt from scratch, so this is not needed now.
- **First release from 0 tasks** (mocked only): ECS blue/green accepts `update-service` with a new revision
  and `--desired-count` on a service with 0 tasks, and the rollback to 0 tasks during and after the bake.
  Drill once on staging (`staging.sh down`, `up`, then Deploy, once passing and once with a broken release).
- `describe-services --include TAGS` works with the deploy role's `ecs:ListTagsForResource` on its two
  services.
