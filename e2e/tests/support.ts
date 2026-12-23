import { expect, request as playwrightRequest, type APIRequestContext, type Page } from "@playwright/test";

/** A required environment variable (the error names it, never its value). */
export function env(name: string): string {
  const value = process.env[name];
  if (!value) {
    throw new Error(`Set ${name} (see e2e/README.md).`);
  }
  return value;
}

export interface Account {
  email: string;
  password: string;
}

export function account(prefix: string): Account {
  return { email: env(`${prefix}_EMAIL`), password: env(`${prefix}_PASSWORD`) };
}

/** Signs in through the login form, like a person, and waits for the dashboard. */
export async function signIn(page: Page, user: Account): Promise<void> {
  await page.goto("/login");
  await expect(page.getByRole("heading", { name: "Sign in" })).toBeVisible();
  await page.getByLabel("Email", { exact: true }).fill(user.email);
  await page.getByLabel("Password", { exact: true }).fill(user.password);
  await page.getByRole("button", { name: "Sign in", exact: true }).click();
  await expect(page.getByRole("heading", { name: "Overview" })).toBeVisible();
}

/** An API client signed in as the user (bearer token from POST /api/auth/login). */
export async function apiAs(user: Account): Promise<APIRequestContext> {
  const baseURL = env("APP_URL");
  const anonymous = await playwrightRequest.newContext({ baseURL });
  const login = await anonymous.post("/api/auth/login", { data: user });
  expect(login.status(), "API sign-in").toBe(200);
  const { accessToken } = (await login.json()) as { accessToken: string };
  await anonymous.dispose();
  return playwrightRequest.newContext({ baseURL, extraHTTPHeaders: { Authorization: `Bearer ${accessToken}` } });
}

/**
 * The version that must answer: green, not blue. EXPECTED_REVISION is the commit being deployed
 * (ecs-deploy.sh sets it); without it the check is skipped (a local run against any version).
 */
export async function expectRevision(api: APIRequestContext): Promise<void> {
  const expected = process.env.EXPECTED_REVISION;
  if (!expected) {
    return;
  }
  for (const path of ["/api/version", "/version.json"]) {
    const response = await api.get(path);
    expect(response.status(), path).toBe(200);
    expect(((await response.json()) as { revision: string }).revision, path).toBe(expected);
  }
}
