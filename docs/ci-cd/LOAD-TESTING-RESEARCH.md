# Load testing between staging and production

**CloudForge engineering research · Proposed release policy**

Run a short, repeatable performance test against the exact release running in staging after its blue/green deployment finishes. Start by reporting results. Once repeated runs can distinguish normal variation from a real slowdown, require a passing result before production promotion. Reserve peak-capacity, spike and endurance tests for separate exercises.

This report proposes a design. No tests were run, no performance baseline exists in this research, and the existing staging receipt does not certify performance.

## What companies actually do

| Evidence | Published practice | What applies to CloudForge |
| --- | --- | --- |
| [Grab Engineering — Catwalk](https://engineering.grab.com/catwalk-evolution) | Grab made staging load testing mandatory for ML application updates. A single command runs the test and returns results to the developer. | Make the test easy to repeat and attach results to the release. Grab describes a specialized model-serving platform. Its policy does not establish a requirement for every web application commit. |
| [Olo — Grafana customer case study](https://grafana.com/success/k6-olo/) | Olo uses k6 thresholds as release-readiness indicators and reviews results in the cloud. Teams run tests regularly or as part of feature work. | Define explicit pass criteria and keep the underlying results available for diagnosis. This vendor-published account does not establish that every Olo deployment is automatically blocked. |
| [Shopify Engineering — performance testing at scale](https://shopify.engineering/scale-performance-testing) | Shopify planned full-scale exercises for Black Friday and Cyber Monday using previous events to inform the workload. It also describes scaled models and user journeys. | Separate routine regression detection from capacity planning. Base peak exercises on expected behavior and demand. |
| [AWS DevOps Blog — automated load-test stage](https://aws.amazon.com/blogs/devops/load-test-applications-in-cicd-pipeline/) | An AWS reference pipeline deploys a sample REST application into development, starts a load test, waits for completion and evaluates the result before production. | Reuse the ordering in GitHub Actions. The example is an implementation guide, so its sample workload is not evidence of a customer's production limits. |

### Practitioner experience

- In an [r/sre discussion](https://www.reddit.com/r/sre/comments/o1u68k), one engineer described combining an annual exercise with a 20-minute JMeter test on staging deployments. The pipeline compared response times and error rates against previous releases. This is a useful example of two test schedules serving different goals.
- An [r/ExperiencedDevs discussion](https://www.reddit.com/r/ExperiencedDevs/comments/11inj9d) describes the tension between realistic production workloads and the risk of disrupting live systems. For CloudForge, keep synthetic release load on staging and observe normal production traffic during bake.
- [Laurent Mavoungou on LinkedIn](https://fr.linkedin.com/posts/laurent-mavoungou-1357b22a5_sre-devops-devsecops-activity-7526667516287397888-69yG) shared a GitHub Actions example where staging passed security and functional checks but failed k6 thresholds. Reviewers need the failing metric, observed value and limit alongside a failed job.

These accounts illustrate possible operating models. They do not establish adoption rates, an ideal test duration or universal latency targets.

## What staging can prove

| Terraform setting | [Staging](../../infra/envs/staging/main.tf) | [Production](../../infra/envs/production/main.tf) |
| --- | --- | --- |
| Desired tasks per service | 1 | 2 |
| Compute | Fargate Spot | Fargate |
| Database instance | db.t4g.micro | db.t4g.small |

Compare a candidate with a known-good release under the same staging configuration, dataset and request rate. A slowdown under those conditions is actionable. Doubling a staging throughput result to estimate production capacity would ignore the shared database, cache behavior and concurrency limits.

For a capacity decision, provision an isolated environment with representative compute, database size, data distribution and scaling policies. Run an approved workload with a cost ceiling, stop conditions and cleanup plan. Repeat after major database, infrastructure or traffic changes.

## Where the check belongs

The [deployment workflow](../../.github/workflows/deploy.yml) already serializes deployments per environment. The [ECS script](../../.github/scripts/ecs-deploy.sh) checks the public release during bake, waits for completion and confirms both running images. The [receipt script](../../.github/scripts/staging-receipt.sh) stores the two verified digests under the commit SHA using a create-only write.

```mermaid
flowchart TD
    A[Deploy verified pair to staging] --> B[Public checks during bake]
    B --> C[Finish both deployments and confirm images]
    C --> D[Record existing functional staging receipt]
    D --> E[Proposed staging load test under deployment lock]
    E --> F{Valid run and passing metrics?}
    F -->|Yes| G[Record performance result for exact pair and test profile]
    F -->|No| H[Publish evidence and withhold qualification]
    G --> I[Manual production request and reviewer approval]
    I --> J[Verify provenance, staging receipt and performance result]
    J --> K[Production blue/green rollout]
```

The diagram shows the proposed enforcement phase. During initial calibration, publish results without changing production eligibility.

### Preserve the identity of the tested release

1. **Keep staging stable.** Run the short test while the staging concurrency lock is held. Skip superseded releases. Verify both image digests and the public build identifiers before and after the test. A change invalidates the run.
2. **Budget time explicitly.** The current job and AWS role session each allow 60 minutes. Reserve time for deployment, recovery and reporting. If there is insufficient time, report an incomplete test. For longer exercises, use a separately coordinated execution that prevents staging replacement or use an isolated environment.
3. **Keep performance evidence separate.** Preserve the functional receipt's existing meaning. Store a protected performance record containing commit, both digests, workload revision, environment profile, timestamp, run link, outcome and baseline. Allow the staging test role to write and production to read.
4. **Prevent stale passes.** In enforcement mode, require a current passing result for the requested pair and approved test profile. A subsequent failure or incomplete attempt must supersede an earlier pass. Historical functional receipts alone cannot qualify a release.
5. **Separate promotion failure from recovery.** A regression after staging bake should block promotion and preserve diagnostics. Keep an explicit, audited recovery path for restoring a previously known-good production release if staging is unavailable.

An operator can request production well after staging has moved on. Testing the staging URL at approval time could measure a different release. Bind the evidence to the release when it actually runs.

## Proposed first experiment

Use the k6 CLI for a small HTTP workload. [Grafana's threshold documentation](https://grafana.com/docs/k6/latest/using-k6/thresholds/) explains that a failed threshold produces a nonzero exit code. A failed functional check alone does not. Add a threshold for the relevant checks and preserve the exit status when publishing reports.

| Phase | Proposed action | Evidence |
| --- | --- | --- |
| Preflight | Confirm staging host, expected builds at `/version.json` and `/api/version`, and a dedicated low-privilege test identity. | Abort on the wrong environment, revision or identity. |
| Warm-up | Start at a low request rate for one minute. Authenticate via `POST /api/auth/login` and reuse sessions. | Exclude warm-up from steady-state latency. Keep credentials and tokens out of reports. |
| Measurement | As a pilot, send two authenticated `GET /api/users/me` requests per second for five minutes. Verify the expected user and response schema. | Expect 600 scheduled reads. Report completed requests and dropped iterations separately. |
| Observe | Correlate client latency and errors with target 5xx, ECS resource use, task replacements, database connections and CPU credits. | Distinguish an application slowdown from a Spot interruption, exhausted generator or unrelated staging traffic. |
| Finish | Recheck versions and digests, publish a summary and retain sanitized measurements. | Make the baseline comparison and decision reproducible. |

This pilot exercises one authenticated database-backed path. It does not represent 600 users, full browser journeys or maximum throughput. Keep anonymous 401 checks separate from the successful-read error rate. Add representative read paths and synthetic datasets as usage becomes known. Avoid real provisioning, destructive writes and third-party side effects.

## Decide whether to block promotion

Start with several repeated runs of the same known-good build. Record the runner location, fixture size, task count, database state and test revision. If the same build alternates between pass and fail, resolve the variation before enforcing the gate.

| Outcome | Decision once enforcement is enabled |
| --- | --- |
| Wrong build, missing test identity, dropped workload, interrupted task or incomplete report | Invalidate the result and withhold promotion. Correct the test conditions before retrying. |
| Wrong user or invalid response body | Block immediately and investigate correctness. |
| Confirmed latency or error regression beyond agreed limits | Block promotion and compare traces, database queries and resource saturation with the baseline. |
| Valid run within agreed limits | Qualify only the measured image pair and workload revision. |

**Illustrative comparison.** If the baseline p95 is 200 ms and the candidate reaches 260 ms, latency increased by 30%. A fixed 500 ms ceiling would miss that change. Use a relative regression budget alongside an absolute user-facing objective after measuring normal variation. With 600 reads, roughly six observations occupy the slowest 1%. Treat p99 as diagnostic until sample volume supports a stable decision.

Before enabling enforcement, demonstrate that a known-good build passes repeatedly, a deliberately slower staging candidate is rejected, a changed image invalidates the run, and a failed rerun cannot reuse a previous pass. Publish the evidence in the GitHub Actions summary so the reviewer can see why the release qualified.

## Recommended cadence

- **Every eligible staging deployment** — keep functional smoke checks and collect a lightweight performance baseline while calibrating.
- **Each production candidate** — require a valid regression result after calibration. Reuse matching evidence while it remains current.
- **Major changes or planned peak events** — run separate capacity, spike or endurance exercises in an isolated environment.
- **Production bake** — monitor actual requests and bounded synthetic checks. Keep saturation testing outside the routine release workflow.

Related reading includes the [production promotion review](PRODUCTION-PROMOTION-RESEARCH.md) and [green validation plan](TESTING-GREEN.md).
