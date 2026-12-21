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
                 roll out backend, then frontend, pinned @sha256:<digest>; wait for COMPLETED
                 check the public URL (page 200, API 401)

Actions → Deploy → Run workflow (environment: production, image_tag: <sha staging runs>)
   └─► "production" environment approval (required reviewer) ─► verify provenance ─► same rollout, same digests
```

## Principles

| Principle | How |
|---|---|
| **Build once, promote** | Staging gets the images the CI run built and smoke-tested, loaded from the run's artifacts, not rebuilt. Production deploys the same digests. ECR tags are immutable, so a SHA can't be overwritten. |
| **Continuous delivery, not deployment** | Staging is automatic. Production needs one click plus an approval, which the study's evidence (and AWS's definition) recommends at this size. |
| **No stored cloud credentials** | OIDC: the job gets 1-hour credentials for the environment's deploy role. That role trusts only `repo:DevOps94-lk@207823658/cloudforge-platform@1496546530:environment:<env>`, so a job gets AWS access only after the environment's protection rules pass. |
| **Least privilege** | The deploy role can push or pull two ECR repositories, register and tag task definitions, update its own two services, and pass its two task roles to ECS. Production's role can't push images at all. Pull requests get no AWS, signing or attestation permission. |
| **Only CI-built images run** | Provenance is signed in `_publish.yml`, which runs only for pushes to `main` after every required check. Every deployment (staging, production, rollback) verifies it first, and verification accepts only provenance signed by `_publish.yml`, for `refs/heads/main`, at the exact commit being deployed, on a GitHub-hosted runner, naming `cloudforge-<component>` with the exact digest. `deploy.yml` can verify but can't produce acceptable provenance. No signing key exists to leak. |
| **Deploy what was verified** | The tag is resolved to a digest once; that digest is verified and written into the task definition (`…/cloudforge-backend@sha256:…`). A tag can't move between verification and deployment. |
| **Fail closed** | A missing image, an unverifiable image, any unexpected AWS error, or an unexpected task definition stops the run with the reason. "Image not found" is the only ECR error treated as "not there yet". |
| **Fail safe** | ECS's circuit breaker rolls back by itself if new tasks never become healthy. `ecs-deploy.sh` notices that, restores any service it already updated, and fails the run. |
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
   unchecked), and that both ECS services exist and are `ACTIVE`. Then, for backend, then frontend:
   1. Record the service's current task definition (for rollback).
   2. Read the family's latest task definition with its tags; Terraform owns everything except the image.
      It must have exactly one container, named after the component.
   3. Register a new revision with only the image changed, to `…/cloudforge-<component>@sha256:<digest>`,
      keeping the tags (except AWS-reserved `aws:*`). Check the registered revision really has that image.
   4. Update the service, then poll until the rollout is `COMPLETED` on that revision and running = desired.
      - Different PRIMARY revision: the circuit breaker rolled back.
      - `FAILED`, no progress within `DEPLOY_ROLLOUT_TIMEOUT` (900 s), or 3 consecutive AWS errors: failure.
   - Backend goes first, so a new frontend never calls an older API.
   - **On any failure** after a service was updated, every updated service is put back on its recorded task
     definition (newest first), and the run fails. See [Recovery](#recovery).
4. **Public check.** When the environment variable `APP_URL` is set: through CloudFront, `/` must answer 200 and
   `/api/users/me` must answer 401. That proves both routes and that authentication is on.

Staging requires APP_URL. After both services and the public smoke check pass, the staging role writes a create-only SSM parameter at /cloudforge/staging/releases/<sha> containing both verified digests. Superseded runs skip this step. Production checks that exact pair before updating ECS, including on rollback. Previously published releases must successfully run through staging once to qualify. Apply the global and both environment Terraform roots before enabling the updated pipeline. Parameter Store consumes one standard parameter per staged commit.

The job summary lists every service with its deployed SHA and digest.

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
| `deploy.yml` | `deploy-<environment>` | `cancel-in-progress: false`, `queue: max`: deployments run one at a time in order (up to 100 waiting); none is interrupted or dropped |

Without `queue: max`, GitHub keeps only one pending run per group and cancels the older pending one. With
three quick merges, the middle deployment would vanish (shown as cancelled). With the queue they all run in
order, and automatic mode skips any that has become older than what staging runs.

## Recovery

| Situation | What happens / what to do |
|---|---|
| New tasks never become healthy | The circuit breaker rolls the service back; the script restores any service it already updated (e.g. backend when frontend fails) and the run is red |
| Rollout times out or AWS keeps failing | Same: updated services are restored, the run is red with the reason |
| A restore itself fails | The run says which service and which task definition to restore. Run Deploy manually with the previous commit, or update the service in the ECS console |
| Public URL check fails | Not rolled back automatically (ECS reports healthy tasks). Look at CloudFront and the ALB, then run Deploy manually with the previous commit if needed |
| Healthy but wrong (a bug) | Actions → **Deploy** → Run workflow, same environment, the **previous** commit SHA (the job summary of the previous run shows it). Manual mode deploys it even though it is older |
| Database migration involved | **Not rolled back.** Restoring task definitions leaves migrations applied (the run warns about this). Rolling back code is only safe if migrations followed expand/contract. Never drop or rename a column in the release that stops using it |

ECR automatically expires only untagged images. Tagged releases remain available to running tasks and rollbacks, so registry storage grows with releases.

## One-time GitHub setup (after the AWS infrastructure exists)

1. **Settings → Environments → New environment `staging`:**
   - Variables:
     - `AWS_DEPLOY_ROLE_ARN`: Terraform output `deploy_role_arn` of `infra/envs/staging`
     - `APP_URL`: Terraform output `url`, without a trailing slash
   - Deployment branches: **Selected branches → `main`**. This also protects publishing, which uses this
     environment.
2. **Environment `production`:** the same variables from `infra/envs/production`, plus:
   - **Required reviewers:** yourself. Keep "prevent self-review" off while you work alone.
   - Deployment branches: **`main`** only.
3. **Settings → Secrets and variables → Actions → Variables (repository):**
   - `AWS_ACCOUNT_ID`: the 12-digit account. The deploy refuses any other account.
   - `AWS_REGION`: `ap-south-1`. Optional, since that's the default.
   - `CD_STAGING_ENABLED`: `true`. Turns on publishing and the automatic staging deployment. Until then CI
     never touches AWS.

None of these are secrets: role ARNs, URLs and account IDs aren't credentials. No AWS secret is stored in GitHub at all.

## Not yet proven

Everything here has passed actionlint, ShellCheck, zizmor and the mocked script tests
(`.github/scripts/tests/run-tests.sh`), but has **not run against AWS or GitHub yet**. Check on the first
real publish and deployment:

- The OIDC subject of the `deployment: false` publish job is still `…:environment:staging` (the role trusts only that).
- `gh attestation verify` with `GITHUB_TOKEN` (`attestations: read`) reads the attestations, and works on an
  `oci://…@sha256:` ECR reference.
- `register-task-definition` with tags succeeds with the role's `ecs:TagResource` permission.
