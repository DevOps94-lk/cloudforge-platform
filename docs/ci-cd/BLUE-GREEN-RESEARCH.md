# Production blue/green deployments for CloudForge

**Technology selection and engineering review** · 21 December 2026 · Proposed design

**Decision:** Keep ECS-native blue/green for both Fargate services. Add a private check of each candidate before it receives public traffic. Treat the backend and frontend as one release for promotion and recovery, even though ECS switches each service independently.

The most important failure to prevent is a **false successful release**. A retry can find the requested image already serving traffic, pass the public check, and record a staging receipt while ECS can still roll that image back. Production would then accept a pair that never finished staging.

This review covers the working tree of `cd/ecs-blue-green` based on `a2253cf`, including the new alarm configuration. It describes the branch and proposed changes. Live IAM behavior, release timing, traffic volume and recovery time still need measurements in AWS. See the [deployment guide](CD-ARCHITECTURE.md) for the existing workflow.

## 1. What the platform has to support

CloudForge serves a React application and a Spring Boot API through CloudFront, WAF and one internal Application Load Balancer (ALB) per environment. The ALB routes `/api/*` to the backend and other paths to the frontend. Each service has two target groups. The active and spare roles alternate between releases, so the name ending in `-green` cannot identify the candidate on every deployment. [Listener rules](../../infra/modules/app/alb.tf) · [Service configuration](../../infra/modules/app/ecs.tf)

| Constraint | Design consequence |
|---|---|
| Two independent ECS services | Old and new application versions can serve requests together. Test mixed versions and recover the pair explicitly. |
| One PostgreSQL database per environment | A migration can affect the live application as soon as the replacement backend starts. Switching traffic back leaves the migrated schema in place. |
| Production runs two tasks per service | Four tasks normally run. If both replacements overlap at full desired capacity, eight can run. Check subnet addresses, Fargate quota and database connection capacity before the first exercise. |
| Staging runs one Spot task per service | Staging can prove routing and rollback logic. Production load and placement require a separate capacity check. |
| Production uses single-AZ RDS | Blue/green protects an application release. A database outage can still affect both revisions. Decide database availability separately. |
| Private ALB and no NAT gateway | A validator needs an explicit network path to the ALB and to any AWS APIs it calls. |

Sources for sizing and network assumptions include the [production root](../../infra/envs/production/main.tf), [staging root](../../infra/envs/staging/main.tf) and [network module](../../infra/modules/network/main.tf).

## 2. Why select native ECS blue/green?

| Option | What it buys | Cost or limitation for CloudForge | Decision |
|---|---|---|---|
| ECS rolling | Small operational footprint and gradual replacement of tasks | Harder to exercise an isolated candidate through the ALB before production traffic arrives | Keep as a baseline |
| **ECS-native blue/green** | Isolated target groups, lifecycle validation and a warm previous revision during bake | Temporary extra capacity and an all-at-once public switch per service | **Adopt** |
| ECS-native canary or linear | Limits initial exposure by shifting a fraction of traffic | Needs representative requests and sufficient time to interpret per-revision metrics | Revisit after measuring traffic |
| ECS with CodeDeploy | Established deployment groups and hooks for teams already using CodeDeploy | Adds another deployment controller and IAM configuration to a branch already using native ECS | Defer |
| Custom switching or EKS with Argo Rollouts | More control over coordination or Kubernetes-native rollout policies | Adds responsibility for a custom controller or a platform migration | Revisit only with a broader platform requirement |

AWS introduced built-in ECS blue/green in July 2025 and subsequently documented native linear and canary strategies. Older CodeDeploy examples remain useful for understanding target groups, but their controller, permissions and lifecycle stages differ. [AWS announcement](https://aws.amazon.com/about-aws/whats-new/2025/07/amazon-ecs-built-in-blue-green-deployments/) · [AWS gradual deployment engineering guide](https://aws.amazon.com/blogs/containers/gradual-deployments-in-amazon-ecs-with-linear-and-canary-strategies/)

**When to reconsider canary.** At an illustrative 20 requests per minute, a 5% canary sees about 10 requests in 10 minutes. If one in 20 candidate requests fails independently, the probability of observing zero failures is roughly 60% (0.95¹⁰). Measure traffic by endpoint before choosing the percentage and duration. Use synthetic transactions to exercise rare operations such as approvals. [Google SRE workbook](https://sre.google/workbook/canarying-releases/)

## 3. Findings from engineering teams and practitioners

The sources answer different questions. AWS documents service behavior. Engineering publications describe practices at a particular scale. Individual reports identify failures to reproduce, without establishing their frequency.

| Evidence | Engineering finding | Application to CloudForge |
|---|---|---|
| [Reddit · ECS and CloudFormation double rollback](https://www.reddit.com/r/aws/comments/1p9w86d/ecs_native_bluegreen_cloudformation_causes_double/) | A developer reported that CloudFormation triggered a second deployment after ECS had already rolled back. CloudForge uses Terraform, so the exact incident differs. | Read the active deployment status before issuing a second recovery command. Give ECS ownership of the live listener weights. |
| [Reddit · ECS deployment logs](https://www.reddit.com/r/aws/comments/1o5t84r/) | A successful rollback can still leave the deploying engineer looking for the cause of the original failure. | Preserve the original failure reason, deployment ARN, alarm and recovery outcome in the job summary. |
| [LinkedIn · Nikita Butakov’s migration account](https://www.linkedin.com/posts/nikitabutakovit_aws-devops-terraform-activity-7477273408167178240-fcZn) | A Docker Compose to ECS migration used Lambda URL checks before CodeDeploy moved traffic. | Use the equivalent native ECS hook to verify candidate behavior before public exposure. |
| [Substack · Seckin Dinc on safer releases](https://seckindinc.substack.com/p/strategies-for-safer-production-releases) | The useful distinction between blue/green and canary is the amount of exposure while collecting release evidence. | Prefer a deterministic pre-switch check until traffic measurements justify a percentage-based rollout. |
| [Twitter Engineering · Manhattan deployments](https://blog.x.com/en/engineering/manhattan-software-deployments-how-we-deploy-twitter-s-large-scale-distributed-database) | Twitter described staged testing before larger deployments across its database fleet. | Qualify staging before production and retain release-specific evidence. This is a historical engineering account. Direct developer posts on X could not be verified. |
| [Stack Overflow · CodeDeploy target groups](https://stackoverflow.com/questions/60684118/aws-codedeploy-requires-two-target-groups-but-why) | The production listener can alternate between the two target groups. | Verify the actual live target on consecutive releases. Avoid hard-coding a color as permanently active. |
| [GitHub · Terraform AWS provider issue 45678](https://github.com/hashicorp/terraform-provider-aws/issues/45678) | A report using provider 6.24.0 describes target-group alternation problems during Terraform-triggered releases. | Test the pinned provider with two consecutive ECS updates and an intervening Terraform plan. Treat the issue as a regression scenario. |
| [Google SRE · Canarying releases](https://sre.google/workbook/canarying-releases/) | A comparison needs enough representative traffic to detect a regression. | Record request volume with error rates. A quiet candidate needs active probes. |
| [Netflix · Automated canary analysis with Kayenta](https://netflixtechblog.com/automated-canary-analysis-at-netflix-with-kayenta-3260bc7acc69) | Kayenta evaluates the candidate against a baseline using multiple signals. | Retain per-target-group errors and latency alongside aggregate alarms. Start with CloudWatch. |
| [Uber · Controlling monorepo rollouts](https://www.uber.com/us/en/blog/controlling-the-rollout-of-large-scale-monorepo-changes/) | Coordinated releases limit how far a bad shared change propagates. | Stop advancing the frontend if the backend degrades. Recover a known compatible image pair. |

## 4. Proposed production release sequence

Blue means the currently serving revision. Green means the replacement. These labels apply separately to the two services.

```mermaid
sequenceDiagram
    participant CI as GitHub Actions
    participant S as SSM and attestation store
    participant ECS as Amazon ECS
    participant V as Private validator
    participant ALB as Internal ALB
    participant CW as CloudWatch
    CI->>S: Verify publisher, commit and staged digest pair
    CI->>CW: Check deployment alarms before starting
    loop Backend, then frontend
        CI->>ECS: Start service revision pinned by digest
        ECS->>ALB: Register candidate and route test requests
        ECS->>V: Invoke POST_TEST_TRAFFIC_SHIFT hook
        V->>ALB: Verify release identity and application behavior
        alt Validation fails
            V-->>ECS: Fail the hook
            ECS-->>CI: Report failure or rollback
            CI->>ECS: Reconcile both service revisions and stop the release
        else Validation succeeds
            V-->>ECS: Pass the hook
            ECS->>ALB: Shift public traffic for this service
            ECS->>CW: Monitor alarms during bake
        end
    end
    CI->>CI: Check public URL through CloudFront
    CI->>ECS: Require both deployments to finish successfully
    CI->>CI: Confirm active digests and record outcome
```

1. **Qualify staging.** Run staging through the same validation and completion checks. Write the create-only SSM receipt only after both services finish successfully, the public checks pass, and active digests match. Superseded runs cannot qualify a release. [Receipt script](../../.github/scripts/staging-receipt.sh)
2. **Authorize production.** Require the production environment approval. Resolve the SHA to two digests, verify their provenance and compare them to the receipt. Record both prior task definition ARNs and the rollback pair before the first update. [Deploy workflow](../../.github/workflows/deploy.yml)
3. **Validate privately.** Configure a test rule for each service on the internal ALB. Use a trusted validator route, restrict access to the validator and prevent a public viewer from selecting green through a forwarded header. Prove this isolation with a negative test through CloudFront. A VPC-connected Lambda can run at `POST_TEST_TRAFFIC_SHIFT`. If it reads Secrets Manager, provide a reachable service endpoint and narrowly scoped read access. [AWS test routing](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/blue-green-deployment-how-it-works.html) · [Lifecycle hook stages](https://docs.aws.amazon.com/AmazonECS/latest/APIReference/API_DeploymentLifecycleHook.html)
4. **Check the actual candidate.** Have the backend return a build identifier and verify it against the expected commit. Exercise readiness and one authenticated read using a dedicated synthetic account. Fetch the frontend HTML and a referenced hashed asset. Verify the frontend build identifier too. These identity checks are proposed additions.
5. **Switch and observe.** Keep the current backend-first order. During frontend rollout, continue to observe the backend for rollback. Require the public check in production as well as staging. The current checks of `/` returning 200 and unauthenticated `/api/users/me` returning 401 establish routing and authentication enforcement. Either version can return those codes.
6. **Close the release.** Require terminal success for both services, including any deployments recovered after a restart. Re-read the active revisions, desired and running counts, and image digests. Save the evidence with the GitHub run.

## 5. Engineering findings in the current branch

| Priority | Finding and consequence | Acceptance criterion |
|---|---|---|
| Blocker | The [deployment IAM policy](../../infra/modules/github-deploy-role/main.tf) scopes describe and stop operations only to service-deployment ARNs. AWS lists required service resources too. A rollout could start and then lose visibility or rollback access. | Scope each action to the required service and deployment ARNs for the two owned services. Exercise describe and stop under the staging role and confirm unrelated services are denied. [AWS authorization reference](https://docs.aws.amazon.com/service-authorization/latest/reference/list_ecs.html) · [ECS permissions example](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/service-deployment-permissions.html) |
| Blocker | In [start_component and finish_component](../../.github/scripts/ecs-deploy.sh), the automatic retry path can wait for traffic, return early and omit the deployment ARN from completion tracking. | Cancel during bake, retry, then trigger an alarm. The job must fail and leave no staging receipt. Track deployments being observed separately from deployments this attempt started. |
| High | A finished backend deployment may have lost its warm previous tasks by the time the frontend fails. Fallback recovery currently waits for traffic only. | Wait for the recovery deployment to finish and verify the previous digest. Report incomplete recovery explicitly if either service fails. |
| High | The [workflow](../../.github/workflows/deploy.yml) allows 75 minutes, credentials last 60 minutes, and [Terraform](../../infra/modules/app/variables.tf) permits bake times up to 1,440 minutes. | Reject configurations that exceed the available execution and credential budget, or design a resumable monitor. Reserve time for recovery and verify the session limit on the IAM role. |
| High | Public smoke testing follows traffic switching. Production can skip it when `APP_URL` is empty. | Fail preflight for missing production URL. A failed private candidate test must leave public traffic on the previous revision. |
| Medium | Terraform ignores the entire listener action. This avoids resetting weights but can hide unexpected target-group changes. | Compare the two configured target group ARNs with the actual listener after each rollout. Allow either valid weight ordering. |

### How to judge an alarm

The [deployment alarm](../../infra/modules/app/alarms.tf) sums target-generated 5xx responses across both groups. It triggers on **more than five errors in each of two consecutive one-minute periods**. Missing data counts as non-breaching. Five failing requests out of five can pass. Six failures out of 10,000 in each minute can trigger rollback. The metric also cannot identify which revision failed.

Keep an absolute count for severe bursts. Add request volume, per-group error rate, ALB-generated 5xx, healthy targets and latency. Select thresholds from observed normal traffic and the service reliability objective. Validate alarm behavior under both low traffic and forced errors. ECS documents that an alarm already in `ALARM` at deployment start can cause monitoring to be ignored for the deployment. Block ordinary promotion in that state and document an explicit recovery path. [AWS alarm behavior](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/deployment-alarm-failure.html)

## 6. Recovery beyond the load balancer

**Database.** Flyway runs as the replacement backend starts. Add compatible columns or tables first, support both representations during the transition, then backfill and switch reads. Remove the old schema in a later release after the rollback window closes. Test the previous backend against the migrated schema before promotion. [Deployment and migration guidance](CD-ARCHITECTURE.md)

**Background workers.** The provisioning worker defaults to disabled. If enabled, both revisions can claim queued jobs before the traffic switch. Verify job payload compatibility, lease expiry and provider idempotency. A candidate with zero HTTP traffic can still perform real work. [Worker defaults](../../backend/src/main/resources/application.yaml) · [Job claiming](../../backend/src/main/java/com/cloudforge/provisioning/application/ProvisioningJobClaimer.java)

**Browsers and static assets.** A browser with old HTML can request an old JavaScript chunk after the frontend switches. The Nginx asset route returns 404 for a missing file. Test an already-open browser across cutover and rollback with a CloudFront cache miss. Keep versioned assets available through the compatibility window if the test fails. [Nginx asset handling](../../frontend/docker/default.conf.template) · [CloudFront behaviors](../../infra/modules/app/cloudfront.tf)

## 7. Staging exercises before production approval

| Exercise | Evidence required to pass |
|---|---|
| Deploy A → B → C, with a Terraform plan between updates | Target groups alternate, listener rules still select the intended services, and the plan leaves live traffic alone. |
| Fail the private green probe | No public requests reach the failed candidate. The deployment reports the hook failure. |
| Cancel a run when both services are baking and retry | The retry follows both deployments through completion. A late alarm prevents qualification. |
| Break the frontend after the backend finishes baking | The previous backend is redeployed successfully, both prior digests are verified, and the release remains failed. |
| Start with an existing alarm or missing production URL | Preflight blocks the ordinary release before the first service update. |
| Exercise old and new clients and a migrated database | Old UI with new API, new UI with previous API, existing browser sessions and rollback all pass the agreed compatibility checks. |
| Simulate a slow rollout and credential expiry | The workflow either completes recovery within its budget or emits a clear incomplete-recovery status with the precise outstanding service. |

For each exercise, capture the commit, image digests, previous and target revisions, deployment ARNs, switch times, alarm history, public check results and final service state. Measure recovery time from the first failure signal until both previous revisions are healthy. Use the results to choose the production bake window. The existing [mock suite](../../.github/scripts/tests/run-tests.sh) can cover control flow. The IAM, listener and alarm exercises require an actual staging deployment.

**Release decision:** retain the native ECS design. Resolve the IAM and retry blockers first, then demonstrate private validation and complete pair recovery in staging before enabling production promotion.
