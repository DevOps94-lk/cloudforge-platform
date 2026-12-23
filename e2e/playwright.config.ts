// Journeys against a DEPLOYED CloudForge environment (no local server). ecs-deploy.sh runs them during
// the blue/green bake, right after the release check, so a failure rolls traffic back.
//
//   APP_URL=https://… E2E_SUITE=full    npx playwright test    (staging: smoke + full journey)
//   APP_URL=https://… E2E_SUITE=limited npx playwright test    (production: read-only smoke only)
//
// Credentials come from environment variables (e2e/README.md). Traces are off on purpose: a trace
// records typed values, including passwords. Screenshots of failures are kept; password fields are
// masked by the browser.
import { defineConfig, devices } from "@playwright/test";

const suite = process.env.E2E_SUITE ?? "limited";
if (suite !== "full" && suite !== "limited") {
  throw new Error(`E2E_SUITE must be "full" or "limited", got "${suite}"`);
}

export default defineConfig({
  testDir: "./tests",
  // The full journey creates data and depends on its own steps: one worker, in file order.
  workers: 1,
  fullyParallel: false,
  forbidOnly: true,
  // One retry absorbs a dropped connection; a real failure fails twice.
  retries: 1,
  timeout: 120_000,
  expect: { timeout: 15_000 },
  reporter: [["list"]],
  grep: suite === "full" ? undefined : /@limited/,
  use: {
    ...devices["Desktop Chrome"],
    baseURL: process.env.APP_URL,
    trace: "off",
    video: "off",
    screenshot: "only-on-failure",
    actionTimeout: 15_000,
    navigationTimeout: 30_000,
  },
});
