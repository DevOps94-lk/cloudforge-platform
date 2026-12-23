# How teams test green before switching traffic

Companion to the [CloudForge deployment review](BLUE-GREEN-RESEARCH.md). This is a proposed test plan. No live deployment was exercised.

## What teams actually do

| Evidence | Practice | Implication for CloudForge |
| --- | --- | --- |
| [Salesforce Hyperforce](https://engineering.salesforce.com/how-salesforce-uses-immutable-infrastructure-in-hyperforce/) | Teams test the new service instances before moving customer traffic. Some services also expose a small fraction of users first. | Test the actual deployed revision. A canary is a separate decision involving real users. |
| [Trendyol Homepage and Recommendation](https://medium.com/trendyol-tech/how-did-we-implement-smoke-tests-for-our-ci-cd-process-in-trendyol-8e69f2789a54) | They keep broad end-to-end coverage in staging and run a small set of API calls against the production candidate with zero customer traffic. They check for successful HTTP responses before increasing traffic. | Keep the production check short. Add identity and response assertions because CloudForge can return a successful HTML page for a misrouted request. |
| [Trendyol rollout design](https://medium.com/trendyol-tech/blue-green-or-canary-why-not-both-d807bb804714) | The team combined pre-traffic smoke tests with gradual exposure and monitoring of errors and latency. | Synthetic requests cover known paths. Observe real traffic for load and usage patterns the suite misses. These two Trendyol posts describe related work. |
| [AWS native ECS walkthrough](https://aws.amazon.com/blogs/aws/accelerate-safe-software-releases-with-new-built-in-blue-green-deployments-in-amazon-ecs/) | AWS demonstrates a Lambda function exercising an upload after test traffic moves to green. | Choose one meaningful application operation. An authenticated read is safer here than creating real infrastructure. |

## What can go wrong with the test itself

In an [r/aws report](https://www.reddit.com/r/aws/comments/cnho8x), a CodeDeploy validation function initially reached the original target group. The developer attributed this to listener propagation. This is one historical observation. It establishes no timing guarantee for native ECS. A [Stack Overflow explanation](https://stackoverflow.com/questions/60684118/aws-codedeploy-requires-two-target-groups-but-why) illustrates how the test and public listeners can point to different target groups. Both discussions concern CodeDeploy. Use the native ECS hooks below for CloudForge.

**First prove which build answered.** A successful login against blue tells us nothing about green. Include an immutable build identifier in the backend response and frontend build manifest. Compare each with the expected build for its signed image digest. Fetch directly through the test route without a shared cache. Retry transient routing delays within a deadline. Never count an unexpected build as a pass.

## Proposed CloudForge release gates

The [current deployment script](../../.github/scripts/ecs-deploy.sh) waits for each component to receive public traffic before checking the public URL. The existing homepage 200 and anonymous user 401 checks cover public routing and authentication denial. They cannot establish that a signed-in user can read data before cutover.

1. **Before deployment** run browser tests in staging with the exact image pair. Exercise login, reload, a protected page and logout. Check that the old frontend still works with the new API and that the new frontend tolerates the old API during rollback. Use backward-compatible database migrations.
2. **Before backend cutover** use an [ECS test traffic rule](https://docs.aws.amazon.com/AmazonECS/latest/developerguide/deploy-blue-green-service.html) and a [POST_TEST_TRAFFIC_SHIFT hook](https://docs.aws.amazon.com/AmazonECS/latest/APIReference/API_DeploymentLifecycleHook.html). Restrict access to the validator through network controls. A caller-supplied header alone is insufficient. Verify the backend build, anonymous denial and an authenticated GET /api/users/me with a dedicated low-privilege account. Assert the expected user identity and JSON schema. Keep tokens out of logs.
3. **Before frontend cutover** verify the candidate build manifest, fetch the JavaScript and CSS referenced by its HTML and check their content types. Run a browser check against the candidate UI and the intended API. Verify a protected screen renders the expected account. Record both build IDs. Confirm normal requests still reach the current public UI.
4. **During bake** repeat the public checks through CloudFront. Watch request counts, target errors, latency and authentication failures. Compare with the previous release under similar traffic. With little traffic, run scheduled synthetic reads. Silence alone gives little evidence.
5. **After bake** require successful terminal ECS deployment status and the expected running image digests for both services before recording a staging receipt. Preserve deployment identifiers, observed builds, test results and recovery time.

Each ECS service switches independently. A failed backend hook should stop the release while blue still serves users. If frontend validation fails after the backend switched, verify the old UI still works and restore the prior backend under the pair rollback policy. To require both candidates to pass together before either switches, coordinate both deployments at their test hooks. A sequential script that waits for the first switch cannot enforce that condition.

## Staging acceptance tests

| Deliberate fault | Required result |
| --- | --- |
| Route the test request to healthy blue | Wrong build detected. No promotion even with HTTP 200. |
| Leave health checks green but break the protected API | Authenticated assertion fails before backend cutover. |
| Return HTML for a missing JavaScript bundle | Asset or browser check blocks frontend cutover. |
| Send the test header through the public distribution | Public client cannot select the candidate. |
| Fail the frontend after the backend switches | Confirm the previous pair serves requests after recovery. No receipt. |
| Trigger a rollback during bake | A retried workflow waits for terminal status and rejects the rolled-back release. |

Start with the wrong-build drill. It verifies that the rest of the test suite is measuring the intended release.
