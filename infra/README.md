# CloudForge infrastructure (Terraform)

AWS infrastructure for running CloudForge: ECS Fargate behind an internal load balancer, reached only
through CloudFront, with PostgreSQL on RDS. Why this shape: [docs/operations/deployment-architecture.md](../docs/operations/deployment-architecture.md).

```
Browser ─HTTPS─► CloudFront + WAF ─VPC origin─► internal ALB ─┬─ /api/* ─► backend  (Fargate)
                                                               └─ other ──► frontend (Fargate)
                                                     backend ─► RDS PostgreSQL (private subnets)
```

## Layout

| Folder | What | State |
|---|---|---|
| `bootstrap/` | S3 bucket + KMS key for Terraform state | local (run once per account) |
| `global/` | ECR repositories, GitHub OIDC provider | S3 `global/` |
| `envs/staging/`, `envs/production/` | One environment each, same module, different settings | S3 `envs/<env>/` |
| `modules/network` | VPC, 2 AZs, public + private subnets, no NAT gateway | |
| `modules/database` | RDS PostgreSQL 17, TLS enforced, password in Secrets Manager | |
| `modules/app` | CloudFront + WAF, VPC origin, internal ALB, ECS cluster, services, logs, secrets, roles | |
| `modules/github-deploy-role` | IAM role GitHub Actions assumes through OIDC, per environment | |
| `modules/environment` | Wires the modules above into one environment | |

## Security decisions

- **No long-lived credentials anywhere.**
  - GitHub Actions deploys through OIDC, trusted only for this repository *and* the matching GitHub environment.
  - The backend uses its ECS task role.
- **Secrets never enter Terraform state.** The database password, JWT key, first-admin and smoke-test-user passwords are ephemeral values, written through write-only attributes into Secrets Manager. ECS injects them at start-up.
- **Only CloudFront is public.**
  - The load balancer is internal, in the private subnets, reached through a CloudFront VPC origin.
  - The database has no internet route.
  - Task security groups accept the load balancer only.
- **WAF at the edge:**
  - AWS managed rules (IP reputation, known bad inputs, common attacks)
  - a per-IP rate limit on `/api/auth/*`, which stops password guessing
  - a general per-IP rate limit
- **Hardened containers:** read-only root filesystem, all Linux capabilities dropped, non-root users.
- **Immutable images:** ECR tags can't be overwritten, so a commit SHA always means the same tested image.
- **Recoverable state:** the state bucket is versioned, KMS-encrypted with rotation, TLS-only and locked with S3-native locking.
- **Three separate safeguards against deleting an environment** (module `environment`), each on by default:

  | Variable | Protects | Staging | Production (default) |
  |---|---|---|---|
  | `deletion_protection` | RDS and ALB refuse deletion | `false` | `true` |
  | `database_final_snapshot` | A last DB snapshot on delete (name with a random suffix, so a later environment of the same name doesn't collide) | `false` | `true` |
  | `secret_recovery_window_days` | Deleted secrets stay restorable | `0` | `30` |

  Turning one off never turns off another: to decommission production, disable deletion protection and still keep the final snapshot. A short-lived **test** production may set all three off in its own `terraform.tfvars` (see the example file).

Accepted findings, each with a reason and an expiry date, are in [`.trivyignore.yaml`](../.trivyignore.yaml): HTTP between CloudFront and the internal ALB, and HTTPS egress from the tasks.

## Cost (approximate, ap-south-1, per month)

| | Staging | Production |
|---|---|---|
| Fargate (backend 0.5 vCPU/1 GB, frontend 0.25 vCPU/0.5 GB) | ~$10 on Spot, 1 each | ~$60, 2 each |
| RDS PostgreSQL | ~$15 (`db.t4g.micro`) | ~$30 (`db.t4g.small`) |
| Internal ALB | ~$20 | ~$20 |
| WAF (web ACL + 5 rules + requests) | ~$10 | ~$10 |
| CloudFront, Secrets Manager, CloudWatch, ECR | ~$5 | ~$10 |
| **Total** | **~$60** | **~$130** |

Shared once per account: state KMS key ~$1. No NAT gateway, no VPC endpoints.

## Prerequisites

- **Terraform** ≥ 1.11 (write-only attributes). Check with `terraform version`.
- **AWS CLI v2**, signed in to the target account with an administrator profile. Use `aws sso login` or `aws configure`; never commit keys.
- **Node.js 22**, for the end-to-end fixtures of staging (`e2e/setup-staging.mjs`).

## First-time setup, step by step

All commands run from `infra/`.

**1. State bucket** (once per account)
```bash
cd bootstrap
terraform init
terraform apply
terraform output        # note state_bucket and state_kms_key_arn
cd ..
```

**2. Shared resources**
```bash
cd global
cp backend.hcl.example backend.hcl            # fill in bucket, region, kms_key_id from step 1
terraform init -backend-config=backend.hcl
terraform apply
terraform output repository_urls
cd ..
```

**Terraform never chooses the application version.** It creates each service with **0 tasks** and a
placeholder image (`not-deployed-by-terraform`, which doesn't exist), and records the wanted task count in
the service tag `DesiredCount`. The Deploy workflow starts the first release like every other one: images
published by CI with provenance, the release check, the journeys, and for production the staging receipt
and approval. No image is ever pushed by hand.

**3. Staging infrastructure** (0 tasks)
```bash
cd envs/staging
cp backend.hcl.example backend.hcl            # same values as step 2
cp terraform.tfvars.example terraform.tfvars  # your admin e-mail and the smoke-test e-mail
terraform init -backend-config=backend.hcl
terraform plan -out=tfplan                     # read it
terraform apply tfplan
terraform output
```
- **Timing:** the first apply takes about 20–30 minutes. The CloudFront VPC origin and distribution take most of it.
- The site answers with an error until step 5: nothing runs yet.

**4. GitHub:** create the `staging` and `production` environments and the repository variables. The full list is in [CD-ARCHITECTURE.md, one-time GitHub setup](../docs/ci-cd/CD-ARCHITECTURE.md#one-time-github-setup-after-the-aws-infrastructure-exists). For staging:
- `APP_URL` = the `url` output.
- `SMOKE_TEST_EMAIL` = `smoke_test_email`. `SMOKE_TEST_PASSWORD` = the value of the secret named by `smoke_test_secret_name` (Secrets Manager console). The backend creates this user (ENGINEER, no team) on its first start, so the first release can pass the signed-in check.
- Variable `E2E_SUITE` = `limited` for now: the full journeys need accounts that step 5 creates through the running app.
- `CD_STAGING_ENABLED=true` turns on automatic staging deployments.

**5. First release to staging.** Merge to `main` (or re-run CI on `main`): CI publishes the images and deploys them. Or run Actions → Deploy → `staging` with a commit CI already published. The deployment scales each service from 0 to its `DesiredCount`; if the release fails, it goes back to 0 tasks. Then:
1. Sign in as the bootstrap admin (password in Secrets Manager under `bootstrap_admin_secret_name`), then remove `bootstrap_admin_email` from `terraform.tfvars` and apply again.
2. `cd e2e && node setup-staging.mjs` (the E2E accounts and policy), then set `E2E_SUITE` back to `full`.
3. Promote a **later** release to production, not this first one: it ran only the read-only journeys.

**6. Production:** steps 3 and 4 in `envs/production` (apply it only when you need it, it costs money), then Actions → Deploy → `production` with a commit staging qualified. Its first release starts the tasks after approval.

## Day-2 operations

| Task | How |
|---|---|
| Deploy a new version | The CD workflow does it: it registers a new task definition revision with the new image and updates the service. ECS deploys it **blue/green**: new tasks start in whichever of the service's two target groups is idle (ECS alternates them, so `*-green` is not always the new one), the listener rule moves traffic over, and the old tasks stay ready for `deployment_bake_time_minutes` (default 10, allowed 5–15 so a deployment and its rollback fit the deploy role's 60-minute session). Terraform ignores which revision a service runs and the listener rule weights. Database migrations must be backward compatible (expand/contract), because the old version keeps running against the migrated database. |
| Change CPU, memory or environment variables | Edit Terraform and apply. That registers a new revision; the next deployment rolls it out. |
| Change the task count | Edit `backend_desired_count` / `frontend_desired_count` and apply: that only changes the service tag `DesiredCount`. The next deployment scales to it. |
| Roll back | During the bake, ECS moves traffic back to the old tasks by itself when the `<name>-<component>-deployment-5xx` alarm fires, and the CD script does the same when its release check fails (wrong version answered, page broken, test user cannot sign in). After the bake, redeploy an earlier commit SHA. |
| Rotate the DB password | Increase `password_version` in `modules/database`, apply, then redeploy the backend. |
| Rotate the JWT key | Increase `jwt_secret_version`, apply, redeploy. Everyone is signed out. |
| Enable real AWS provisioning | Attach the needed policy to the role named by the `backend_task_role_name` output, and set `CLOUDFORGE_PROVISIONING_AWS_MODE`. |
| Custom domain | Issue an ACM certificate in **us-east-1**, then set `domain_name` and `acm_certificate_arn` and apply. Point DNS at `cloudfront_domain_name`. |
| Tear down staging | `infra/scripts/staging.sh down` (set `CD_STAGING_ENABLED` to `false` first; the database is not kept). `status` lists what is left, `up` recreates it with 0 tasks and prints the steps to start the first release. |

## Validating changes locally

```bash
terraform fmt -recursive -check
for d in bootstrap global envs/staging envs/production; do
  (cd $d && terraform init -backend=false -input=false -lockfile=readonly && terraform validate)
done
```
CI runs the same checks (`_terraform.yml`) whenever `infra/` changes, and its Trivy job scans this folder for
misconfigurations on every pull request. `-lockfile=readonly` fails if a root's `.terraform.lock.hcl` doesn't
match its provider constraints: update the lock file (`terraform init -upgrade`) in the same pull request.
