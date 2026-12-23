# Production promotion at CloudForge

**Engineering research and architecture recommendation**

Keep one reusable [deployment workflow](../../.github/workflows/deploy.yml) for staging and production. Automatically deploy eligible builds to staging. Let a reviewer approve the exact backend and frontend images that passed staging before production rollout. Invest next in testing the candidate before traffic switches and proving recovery when only one service has switched.

This report compares published engineering practices with the repository. It does not certify live GitHub settings, AWS permissions or production readiness.

## Three decisions behind a release

| Decision | CloudForge recommendation | Reason |
| --- | --- | --- |
| Which images may run? | Build once, verify provenance and match both image digests against a staging receipt. | A commit identifies source. The digest identifies the artifact actually tested. |
| Who authorizes production? | Start promotion manually and enforce reviewer approval through the GitHub production environment. | Starting a workflow and approving its deployment are separate actions. |
| How do users reach the new version? | Use ECS blue/green in both environments. Validate green privately before switching, then monitor public traffic during bake. | Staging exercises the deployment mechanism. Production still has distinct credentials, configuration, data and load. |

The case studies support several ways to implement these decisions. They do not establish a universal number of workflow files. A shared implementation fits CloudForge because the same team deploys the same two services through the same ECS operations.

## Company engineering reports and case studies

### Perry Street Software — approval around a limited ECS rollout

The [AWS customer case study](https://aws.amazon.com/blogs/containers/how-perry-street-software-implemented-resilient-deployment-strategies-with-amazon-ecs/) describes separate pipelines for application servers, search servers and workers. Each follows the same sequence. An operator approves a limited-capacity ECS deployment, observes it and approves expansion to full capacity. The team combines application error reports with load balancer, database and cache telemetry because one health endpoint cannot represent all API behavior.

**CloudForge takeaway.** A second approval is useful when the reviewer has new evidence to evaluate. Keep one production approval for now. Give the reviewer the build identity, staging results and rollback target. Consider independent pipelines if the services acquire separate owners or release schedules.

### Amazon — compatibility while versions coexist

The [Amazon Builders’ Library](https://aws.amazon.com/builders-library/automating-safe-hands-off-deployments/) describes automated release stages, including a pre-production test where a small part of the fleet runs the new version alongside the current version. This can reveal a new writer producing data that an older reader cannot understand. Production deployments proceed in stages with monitoring and rollback.

**CloudForge takeaway.** Exercise the old frontend against the new API and the new frontend against the old API. Verify that the previous backend can read records written by the candidate. Keep destructive schema changes separate until the rollback window closes.

### GitHub — why a small canary missed failures

In [Improving how we deploy GitHub](https://github.blog/enterprise-software/devops/improving-how-we-deploy-github/), GitHub explains that an initial canary covering up to 2% of traffic missed failures that surfaced at full rollout. The team introduced a second stage at 20% to catch more issues before exposing everyone.

**CloudForge takeaway.** Choose exposure based on how often meaningful requests occur. At 100 requests per hour, a 2% canary would receive only two requests per hour on average. Scripted authenticated checks provide more predictable coverage at that volume. This example is illustrative. CloudForge traffic was not measured.

### Salesforce — testing the deployed candidate

[Salesforce Engineering](https://engineering.salesforce.com/how-salesforce-uses-immutable-infrastructure-in-hyperforce/) describes Hyperforce teams testing new instances before routing customer traffic to them. Some services also use a canary to observe a limited amount of customer traffic.

**CloudForge takeaway.** Test the deployed candidate with its environment-specific permissions, network routes and database connection. Confirm the expected build answered every test. A healthy response from the previous version can hide a routing mistake.

### Trendyol — short production checks and broader staging coverage

The [Homepage and Recommendation team](https://medium.com/trendyol-tech/how-did-we-implement-smoke-tests-for-our-ci-cd-process-in-trendyol-8e69f2789a54) describes broad end-to-end staging tests and a smaller set of API calls against the candidate before customer exposure. A [related engineering account](https://medium.com/trendyol-tech/blue-green-or-canary-why-not-both-d807bb804714) explains how the team combined smoke tests with gradual traffic increases and monitoring.

**CloudForge takeaway.** Run complete user journeys in staging. In production, use a dedicated low-privilege account to verify login and a safe read. Avoid provisioning real infrastructure as a smoke test.

## Practitioner reports

These are individual experiences and discussions. They help identify failure cases and design options. They do not measure industry adoption.

| Source | Reported experience | Application to CloudForge |
| --- | --- | --- |
| [Ivan Valkov on LinkedIn](https://www.linkedin.com/posts/ivan-valkov_we-deploy-to-production-multiple-times-a-activity-7398714004438716416-744R) | GitHub Actions builds changed services. Argo CD deploys staging. Successful checks generate a production promotion PR for human review. Checks run again after approval. | Present an eligible release to the reviewer automatically. This convenience can be implemented in GitHub Actions without introducing a Kubernetes control plane. |
| [Reddit discussion on staging promotion](https://www.reddit.com/r/devops/comments/1p20f7z/how_do_you_move_a_tested_api_from_staging_to/) | Participants discuss promoting a built image, pausing for approval and automating production deployment. | Document separately what makes a release eligible and who may authorize it. |
| [Reddit report on concurrent builds](https://www.reddit.com/r/devops/comments/1baligu) | A team using GitHub Actions, ECR and Fargate encountered overlapping branch histories when promoting images built on feature branches. | Build the merged commit and retain its immutable image pair. Check for an unintended downgrade when approving an older release. |
| [Reddit report on ECS test routing](https://www.reddit.com/r/aws/comments/cnho8x) | A CodeDeploy hook initially reached the original target group. | Verify response identity. This historical CodeDeploy observation gives no timing guarantee for native ECS. |

## Current CloudForge implementation

The following sequence describes the repository. The production approval step depends on external configuration.

```mermaid
flowchart TD
    A[Eligible push to main] --> B[CI checks and image publication]
    B --> C[Shared deploy.yml for staging]
    C --> D[Verify provenance and resolve both digests]
    D --> E[Switch backend then frontend through ECS]
    E --> F[Check public release during bake]
    F --> G[Wait for both deployments and confirm running images]
    G --> H[Record staging receipt]
    H --> I[Operator selects production and commit SHA]
    I --> J[GitHub environment approval if configured]
    J --> K[Shared deploy.yml for production]
    K --> L[Verify provenance and compare both digests with receipt]
    L --> M{Exact match?}
    M -->|No| N[Stop before rollout]
    M -->|Yes| O[Repeat ECS rollout and signed-in release check]
    O --> P[Wait for completion and confirm running images]
```

- [CI](../../.github/workflows/ci.yml) calls the shared workflow after eligible image publication. The [deployment workflow](../../.github/workflows/deploy.yml) also supports manual runs.
- The [receipt script](../../.github/scripts/staging-receipt.sh) compares both verified digests. A receipt demonstrates a past staging pass for that pair. Staging may have advanced since then.
- The [ECS script](../../.github/scripts/ecs-deploy.sh) checks the page, frontend bundle, frontend and backend versions, and anonymous API denial after traffic switches. It requires a smoke user in production. Staging can warn and skip signed-in checks when the user is absent.
- The script waits for deployment completion and confirms running images before a successful return. The workflow records a staging receipt only after a successful rollout that was not superseded.
- [GitHub environment protection](https://docs.github.com/en/actions/reference/workflows-and-actions/deployments-and-environments) controls reviewer enforcement. Verify required reviewers, self-review restrictions and permitted deployment branches in the repository settings before relying on those controls.

## Technology selection

| Option | When it fits | Decision for CloudForge |
| --- | --- | --- |
| Shared workflow with environment-specific controls | The release procedure is common and approval policies differ. | Keep. Test the same deployment code in staging. |
| Separate entry workflows calling shared deployment logic | Different teams own release schedules or need distinct trigger permissions. | Revisit when ownership changes. Avoid copying the ECS script. |
| GitOps promotion PR with Argo CD | A team already operates Kubernetes and reviews desired state through Git. | Defer. The current platform uses ECS. |
| Progressive canary traffic | Real request volume supports meaningful comparisons and operators can act on the results. | Evaluate after measuring production traffic and failure rates. |

## Recommended changes and acceptance tests

| Priority | Change | Evidence required |
| --- | --- | --- |
| Before production | Verify the production environment and AWS role boundary. | An unauthorized branch cannot deploy. A pending approval prevents the deployment job from assuming its AWS role. |
| Before production | Test green privately through an [ECS test route and lifecycle hook](https://aws.amazon.com/blogs/aws/accelerate-safe-software-releases-with-new-built-in-blue-green-deployments-in-amazon-ecs/). | A healthy response from blue fails the identity check. Broken candidate authentication blocks the switch. Public clients cannot select green. |
| Before production | Rehearse partial failure and retry in staging. | Fail frontend validation after backend cutover. Verify both previous images serve requests after recovery and no receipt is issued for the failed pair. |
| Next | Require authenticated staging checks for production eligibility. | Removing the staging smoke credentials prevents qualification. |
| Next | Test mixed versions and database rollback. | The previous backend reads candidate-written data and the previous UI works with the new API. |
| Next | Improve the reviewer summary. | Show the candidate commit, both digests, staging run, signed-in result, active alarms and previous production pair. Flag an older candidate for explicit rollback review. |

**Important sequencing constraint.** ECS switches the two services independently. A per-service test hook can protect each switch. If both candidates must pass together before either receives public traffic, the rollout must start both deployments and coordinate their validation. The current sequential loop cannot provide that guarantee.

For implementation details, see the [deployment guide](CD-ARCHITECTURE.md), [blue/green technology review](BLUE-GREEN-RESEARCH.md) and [green validation test plan](TESTING-GREEN.md).
