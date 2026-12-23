// Limited, read-only journey: runs in every environment, production included (tag @limited). It
// signs in with the low-privilege smoke-test user and only reads, so it never changes data.
import { expect, request, test } from "@playwright/test";
import { account, apiAs, env, expectRevision, signIn } from "./support";

test.describe("@limited read-only smoke", () => {
  test("the deployed version answers and anonymous API calls are refused", async () => {
    const anonymous = await request.newContext({ baseURL: env("APP_URL") });
    await expectRevision(anonymous);
    expect((await anonymous.get("/api/users/me")).status()).toBe(401);
    expect((await anonymous.get("/api/admin/users")).status()).toBe(401);
    await anonymous.dispose();
  });

  test("a user signs in and the main pages load", async ({ page }) => {
    await signIn(page, account("SMOKE_TEST"));

    await page.goto("/catalog");
    await expect(page.getByRole("heading", { level: 1, name: "Resource catalog" })).toBeVisible();

    await page.goto("/requests");
    await expect(page.getByRole("heading", { level: 1, name: "My requests" })).toBeVisible();

    await page.goto("/requests/new");
    await expect(page.getByRole("heading", { level: 1, name: "New request" })).toBeVisible();
    await expect(page.getByRole("button", { name: /Kubernetes namespace/ })).toBeVisible();

    await expect(page.getByRole("button", { name: /^Notifications/ })).toBeVisible();
  });

  test("the user's own data comes from the database, and admin data stays closed", async () => {
    const smoke = account("SMOKE_TEST");
    const api = await apiAs(smoke);
    const me = await api.get("/api/users/me");
    expect(me.status()).toBe(200);
    expect(((await me.json()) as { email: string }).email.toLowerCase()).toBe(smoke.email.toLowerCase());
    expect((await api.get("/api/requests?scope=MINE")).status()).toBe(200);
    expect((await api.get("/api/resource-types")).status()).toBe(200);
    // An ENGINEER must not reach administration endpoints.
    expect((await api.get("/api/admin/users")).status()).toBe(403);
    await api.dispose();
  });
});
