// Full journey, staging only (E2E_SUITE=full): an engineer requests a Kubernetes namespace in the
// browser, their manager approves it in the browser, the provisioning worker (MOCK provider in
// staging) creates it, and the engineer sees the result and a notification. Along the way it checks
// what the database recorded through the API: status, audit trail, and that nobody can approve their
// own request. It writes test data, so it never runs in production.
//
// Needs the fixtures of e2e/setup-staging.sh: E2E_ENGINEER_* (ENGINEER whose manager is E2E_MANAGER_*)
// and a policy allowing K8S_NAMESPACE in DEVELOPMENT with at most 1 CPU and 1 Gi.
import { expect, test, type APIRequestContext, type Browser, type Page } from "@playwright/test";
import { account, apiAs, expectRevision, signIn, type Account } from "./support";

// Unique per run, a valid DNS label: "e2e-" + base36 time + random.
const namespace = `e2e-${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 6)}`;

interface RequestResponse {
  id: string;
  requestNumber: string;
  status: string;
}

test.describe.serial("full journey: request, approval, provisioning job, notification", () => {
  // Read in beforeAll, not at load time: listing or the limited suite must not need these accounts.
  let engineer: Account;
  let manager: Account;
  let engineerPage: Page;
  let engineerApi: APIRequestContext;
  let requestId = "";

  async function pageFor(browser: Browser): Promise<Page> {
    const context = await browser.newContext();
    return context.newPage();
  }

  test.beforeAll(async ({ browser }) => {
    engineer = account("E2E_ENGINEER");
    manager = account("E2E_MANAGER");
    engineerPage = await pageFor(browser);
    engineerApi = await apiAs(engineer);
    await expectRevision(engineerApi);
  });

  test.afterAll(async () => {
    await engineerPage?.context().close();
    await engineerApi?.dispose();
  });

  test("the engineer requests a namespace in the browser", async () => {
    const page = engineerPage;
    await signIn(page, engineer);
    await page.goto("/requests/new?type=K8S_NAMESPACE");
    await page.getByRole("radio", { name: "Development", exact: true }).click();
    await page.getByLabel("Namespace", { exact: true }).fill(namespace);
    await page.getByLabel("CPU quota", { exact: true }).fill("1");
    await page.getByLabel("Memory quota", { exact: true }).fill("1");
    await page.getByRole("button", { name: "Continue", exact: true }).click();
    await page.getByLabel("Business justification", { exact: true }).fill("Automated end-to-end check of a CloudForge release.");
    await page.getByRole("button", { name: "Continue", exact: true }).click();
    await expect(page.getByText(namespace)).toBeVisible();
    await page.getByRole("button", { name: "Submit for approval", exact: true }).click();

    await expect(page).toHaveURL(/\/requests\/[0-9a-f-]{36}$/);
    await expect(page.getByText("Pending approval", { exact: true }).first()).toBeVisible();
    requestId = page.url().split("/").pop() ?? "";

    // The database has it, pending, assigned to the manager.
    const stored = await engineerApi.get(`/api/requests/${requestId}`);
    expect(stored.status()).toBe(200);
    expect(((await stored.json()) as RequestResponse).status).toBe("PENDING_APPROVAL");
  });

  test("the engineer cannot approve their own request", async () => {
    const attempt = await engineerApi.post(`/api/requests/${requestId}/approve`, { data: { comment: "self" } });
    // A business rule, not a missing permission: 422 with this exact code (RequestAccessPolicy).
    expect(attempt.status()).toBe(422);
    expect((await attempt.json()).code).toBe("SELF_APPROVAL_FORBIDDEN");
  });

  test("the manager sees it waiting and approves it in the browser", async ({ browser }) => {
    const page = await pageFor(browser);
    try {
      await signIn(page, manager);
      await page.goto("/approvals");
      const pending = page.getByRole("table", { name: "Pending approvals" });
      await expect(pending).toBeVisible();

      await page.goto(`/requests/${requestId}`);
      await page.getByLabel("Comment", { exact: true }).fill("Approved by the end-to-end journey.");
      await page.getByRole("button", { name: "Approve", exact: true }).click();
      await page.getByRole("alertdialog").getByRole("button", { name: "Approve request", exact: true }).click();
      await expect(page.locator("blockquote", { hasText: "Approved by the end-to-end journey." })).toBeVisible();
    } finally {
      await page.context().close();
    }
  });

  test("the provisioning job runs in the background and the request becomes provisioned", async () => {
    // Worker poll interval 10 s, MOCK provider: done well within a minute.
    await expect
      .poll(
        async () => {
          const response = await engineerApi.get(`/api/requests/${requestId}`);
          const status = ((await response.json()) as RequestResponse).status;
          if (status === "PROVISIONING_FAILED") {
            throw new Error("Provisioning failed: check the staging worker and the K8S_NAMESPACE mock mode.");
          }
          return status;
        },
        { timeout: 90_000, intervals: [2_000, 5_000] },
      )
      .toBe("PROVISIONED");
  });

  test("the audit trail recorded every step", async () => {
    const response = await engineerApi.get(`/api/requests/${requestId}/audit?size=50`);
    expect(response.status()).toBe(200);
    const actions = ((await response.json()) as { content: { action: string }[] }).content.map((e) => e.action);
    for (const action of ["REQUEST_APPROVED", "PROVISIONING_QUEUED", "PROVISIONING_SUCCEEDED"]) {
      expect(actions, `audit trail of ${requestId}`).toContain(action);
    }
  });

  test("the engineer sees the created resource and a notification", async () => {
    const page = engineerPage;
    await page.goto(`/requests/${requestId}`);
    await expect(page.getByText("Created resource")).toBeVisible();
    await expect(page.getByRole("button", { name: /^Notifications, \d+ unread$/ })).toBeVisible();
  });
});
