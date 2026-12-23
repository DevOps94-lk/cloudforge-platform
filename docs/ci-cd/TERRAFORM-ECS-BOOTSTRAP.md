# Terraform first, then the first ECS release

**CloudForge engineering research and proposed operating model**  
Scope covers the working tree on `fix/production-safeguards` based on `825feab`, including uncommitted zero-task bootstrap changes. This is a design review. The first deployment has not been exercised in AWS as part of this research.

## Decision

Keep the infrastructure-first design already in progress. Terraform creates ECS services at zero tasks. GitHub Actions verifies both application images, registers digest-pinned task definitions and activates the services. Keep Terraform permissions separate from release permissions. Add a protected infrastructure plan and apply process alongside the existing credential-free checks.

The strongest evidence supports separating provisioning from release operations. The sources do not establish that most companies start ECS at zero tasks. That choice fits CloudForge because its GitHub deployment role depends on resources created by the environment, and its first production release must pass the same checks as later releases.

## What the published examples actually show

| Evidence | Observed practice | Limits and lesson |
| --- | --- | --- |
| [KINTO Technologies engineering blog](https://blog.kinto-technologies.com/posts/2023-06-27-ECS-BlueGreenDeployment/) (Japanese) | The team describes operating ECS blue/green using Terraform for AWS resources and GitHub Actions for task sets and ALB routing. It checks task-set counts before switching traffic. | A real company example of ownership boundaries. Their external deployment controller differs from CloudForge's native ECS strategy. The article does not specify how the first image arrived. |
| [AWS Containers walkthrough using Terraform and GitHub Actions](https://aws.amazon.com/blogs/containers/scaling-iac-and-ci-cd-pipelines-with-terraform-and-github-actions-and-aws-proton/) | The sample starts a real demo container compatible with the configured port and health check. A later pipeline job builds and replaces it. | Direct evidence for the running-placeholder alternative. It is a historical AWS reference implementation, not a customer adoption survey. CloudForge need not adopt Proton. |
| [GitHub's ECS deployment guide](https://docs.github.com/en/actions/how-tos/deploy/deploy-to-third-party-platforms/amazon-elastic-container-service) | The example assumes ECR, an ECS cluster, service and task definition already exist. Actions builds and publishes the application and deploys an updated task definition. | Documents the handoff to CD. The guide leaves initial service provisioning to the operator. |
| [Gruntwork Terratest ECS example](https://github.com/gruntwork-io/terratest/blob/main/examples/terraform-aws-ecs-example/main.tf) | The Terraform example creates a Fargate service with zero desired tasks and a task definition. | Demonstrates provisioning mechanics. It does not validate native blue/green activation or pair rollback. |
| [Reddit discussion in r/Terraform](https://www.reddit.com/r/Terraform/comments/15beppr) | Engineers discuss checking ECR for an image, selecting an explicit version and passing release information from CI. | Knowing that a repository contains an image says nothing about which release passed staging. Select a verified pair explicitly. |
| [Enamul Rahman on LinkedIn](https://www.linkedin.com/posts/enamul-rahman-a8852b1b2_github-enamulrahmanmemos-aws-infra-my-activity-7439241523696680960-SpAn) | A project author describes GitHub OIDC, SHA-tagged ECR images, Terraform apply and a health check on main pushes. | A practitioner example of Terraform participating in each release. CloudForge already gives CD control over revisions, so applying Terraform on every image change would add another owner. |

### Choosing the first-service pattern

| Pattern | First running task | Main trade-off |
| --- | --- | --- |
| Zero-task service, then CD activation | Verified application digest | Requires an explicit scale-up, a safe empty state and a tested failure path. Recommended here. |
| Live placeholder | A separately maintained bootstrap image | Can demonstrate load balancer health early. Must satisfy probes, run safely and avoid exposing demo content or unnecessary secrets. |
| Registry first, then build, then Terraform service creation | A release verified before apply | Useful when Terraform owns revisions. Requires a publication role available before the service and a protected way to pass the approved pair into apply. |

[AWS documents zero-count behavior](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/deployment-type-ecs.html) for rolling deployments. Digest resolution waits for a deployment with positive desired count. CloudForge passes digests directly. That documentation alone does not prove the first native blue/green transition behaves like a later rollout. Rehearse it in a disposable environment.

## Current repository findings

| Area | What the working tree does | Operational consequence |
| --- | --- | --- |
| [Terraform CI](../../.github/workflows/_terraform.yml) | Formats and validates roots without AWS credentials or a backend, using committed lock files. | A green check does not mean anyone reviewed a live plan or applied it. |
| [Foundation](../../infra/global/main.tf) and [environment](../../infra/modules/environment/main.tf) | Global creates ECR and handles the GitHub OIDC provider. The environment creates a deploy role scoped to its services. | Create staging before relying on the current publisher. ECR alone does not provide its role. |
| [ECS services](../../infra/modules/app/ecs.tf) | Both services start at zero. The placeholder tag is intentionally absent from ECR. Terraform sets a DesiredCount tag and ignores subsequent changes to task definition and desired count. | Never scale the placeholder directly. A tag change needs a deployment or explicit reconciliation to change running capacity. |
| [CI](../../.github/workflows/ci.yml) and [publisher](../../.github/workflows/_publish.yml) | Publishing uses the staging role. It requires a qualifying push to main, staging CD enabled and a nonempty image selection. | An infrastructure-only merge, changing a variable or manually dispatching CI does not publish the first pair. Manual Deploy needs images that already exist. |
| [Deploy script](../../.github/scripts/ecs-deploy.sh) | Reads the target count, registers a revision with the verified digest and requests the target count. First-release recovery requests zero and checks desired count. | Acknowledging zero desired tasks does not prove running and pending tasks have drained. Verify actual convergence. |
| [Infrastructure guide](../../infra/README.md) | The updated guide describes zero tasks and a first staging release via CI or an existing published commit. | Distinguish re-running an eligible push run from starting a new manual CI dispatch. Only the former retains the push event required by the current publish condition. |

## Recommended first release sequence

```mermaid
flowchart TD
    A[One-time trusted bootstrap] --> B[Global state, ECR and OIDC prerequisites]
    B --> C[Apply staging with zero tasks]
    C --> D[Configure GitHub staging role, URL and test accounts]
    D --> E[Eligible main push builds and attests both images]
    E --> F[Verify digests and activate staging]
    F --> G[Verify signed-in checks, E2E and terminal service state]
    G --> H[Record staging receipt]
    B --> I[Protected production infrastructure apply at zero tasks]
    I --> J[Configure production role, protection and smoke identity]
    H --> K[Request approved production release]
    J --> K
    K --> L[Verify provenance and exact staging receipt]
    L --> M[Activate production and verify both services]
```

1. **Establish trust once.** A trusted operator or existing platform role creates the [state foundation](../../infra/bootstrap/main.tf) and initial AWS trust. Protect the bootstrap root's local state separately. The first Terraform runner cannot assume a role that its own apply has yet to create.
2. **Provision the empty environment.** Verify the account, region, state key, cluster, services, target groups, expected counts and alarms. Keep the public hostname behind a maintenance response or withhold public cutover while the services have no healthy targets. Distinguish infrastructure readiness from application readiness.
3. **Prepare first-use credentials.** Configure role ARN, account, URL, smoke identity and environment-specific E2E settings. The [smoke secret](../../infra/modules/app/secrets.tf) and [application bootstrap](../../backend/src/main/java/com/cloudforge/identity/application/SmokeUserBootstrap.java) must agree. A fresh database cannot contain manually prepared browser fixtures until it has been initialized. Verify the staging fixture setup order before requiring a full first-run journey. Never grant a receipt for tests that did not run under the selected policy.
4. **Publish once.** For an empty registry use a qualifying main push through the existing CI path. For a future repeatable bootstrap, add a protected first-publish trigger that selects the trusted main commit and executes the same checks and attestation flow. If a verified pair already exists, reuse it through Deploy. Never rebuild just for production.
5. **Activate and verify.** Apply each real task definition and positive desired count together. Confirm actual running counts, healthy targets, expected versions, login and a database-backed read. Require terminal ECS success and matching digests for both services. Record the [staging receipt](../../.github/scripts/staging-receipt.sh) only after qualification.
6. **Promote.** Require production approval, validate the exact staged pair and use the [same deployment workflow](../../.github/workflows/deploy.yml). The first activation has no prior healthy version. Later releases can use normal blue/green rollback.

## Recommended Terraform pipeline on GitHub Actions

Keep the existing reusable validation workflow. Add one protected infrastructure workflow with explicit root selection and separate plan and apply jobs. This is a proposal. No workflow is added by this report.

| Stage | Trigger and permissions | Required behavior |
| --- | --- | --- |
| Validate | Pull requests, no AWS credentials | Run formatting, initialization without backend, validation and policy checks. Include every affected root when shared modules change. Avoid privileged execution of untrusted PR code. |
| Plan | Trusted main revision, manual dispatch initially | Select a root from an allowlist. Verify AWS account and state key. Assume a narrowly scoped plan role with necessary state and lock access. Generate a fresh saved plan and sanitized change summary. |
| Review | Protected GitHub environment for the matching root | Show commit, account, root, replacements, deletes, IAM changes, public exposure and database safeguards. Require an independent reviewer for production and global changes where available. |
| Apply | Approved job with a distinct write role | Use the same commit, Terraform version, provider lock file, root and approved saved plan. Verify artifact identity. Reject stale plans and re-plan for fresh approval. Never silently replace the reviewed plan. |
| Verify | After successful apply | Check expected outputs, user-facing availability where applicable and task counts. Re-plan for unexpected drift. Avoid publishing secrets or complete state. |
| Drift and teardown | Scheduled read-only drift review, separate manual destroy path | Alert on drift. Require a fresh destroy plan, explicit environment confirmation and data-retention review. Never destroy permanent production as a side effect of a branch deletion. |

### Controls that matter for this repository

- **OIDC boundaries.** Use [GitHub's AWS OIDC guidance](https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-aws) and [AWS Terraform security guidance](https://docs.aws.amazon.com/prescriptive-guidance/latest/terraform-aws-provider-best-practices/security.html). Match the actual repository subject format and audience. Separate infrastructure and application environments so a deploy job cannot assume the Terraform apply role. Restrict trusted branches, protect workflow changes and pin actions to reviewed commit SHAs.
- **State and concurrency.** Retain distinct state keys and [S3 native locking](https://developer.hashicorp.com/terraform/language/backend/s3). Serialize applies by root. Coordinate each environment's apply and application rollout using the same GitHub concurrency group or another shared lock. Terraform state locking alone cannot stop an ECS update. Let running applies finish.
- **Plan handling.** [HashiCorp's automation guide](https://developer.hashicorp.com/terraform/tutorials/automation/automate-terraform) explains saved-plan sensitivity and filesystem requirements. Keep binary plans encrypted with tightly restricted access and short retention. Bind them to the workflow run and commit. If using separate runners, preserve compatible paths and runtime. Do not post raw plans to public PRs.
- **Runtime ownership.** In the current design CD owns task count. If Application Auto Scaling takes over later, remove routine count resets from CD. After an infrastructure-only change to secrets, CPU or task configuration, explicitly roll the current verified image onto the new revision and check the result. Ignored Terraform attributes require operational checks.

## Acceptance tests before calling bootstrap complete

| Rehearsal | Passing evidence |
| --- | --- |
| Empty ECR and fresh staging | Apply finishes with zero running tasks. No placeholder pull failures. A trusted CI run publishes and activates both real images. |
| Invalid or missing DesiredCount | Deployment stops before modifying either service. |
| Missing signed image, staging receipt or digest mismatch | Production remains at zero on first activation. No customer traffic reaches an unqualified release. |
| Backend starts, frontend fails | Both services return to their prior empty state. Verify desired, running and pending counts reach zero, targets drain and no receipt is issued. Investigate any database writes separately. |
| Runner stops between services | A new run reconciles actual ECS state and durable release evidence. It can distinguish a partially activated first release from an earlier healthy pair. |
| Repeat apply after successful release | Neither service scales back to zero or reverts to the placeholder. An unchanged apply produces no unexpected replacement. |
| Second application release fails | The previous real pair is restored and checked. This exercises a different recovery path from first activation. |

The [shell test suite](../../.github/scripts/tests/run-tests.sh) already includes mocked first-release, retry and count-change cases. Live native ECS behavior, IAM, target registration, credentials and database initialization still require a disposable rehearsal. Capture the plan summary, workflow run, image digests, service events and recovery timings as evidence.

For related decisions see [production promotion](PRODUCTION-PROMOTION-RESEARCH.md) and [candidate validation](TESTING-GREEN.md).
