#!/usr/bin/env node
// Creates (or repairs) the fixtures of the full end-to-end journey in STAGING, through the admin API.
// Run it after every `infra/scripts/staging.sh up` (a new staging starts with an empty database), and
// again whenever you rotate the test passwords. Safe to re-run: it changes only what is missing or
// different.
//
//   cd e2e
//   export ADMIN_EMAIL=you@example.com             # the bootstrap admin (bootstrap_admin_email)
//   read -rs E2E_ENGINEER_PASSWORD; export E2E_ENGINEER_PASSWORD   # same values as the GitHub secrets
//   read -rs E2E_MANAGER_PASSWORD;  export E2E_MANAGER_PASSWORD
//   node setup-staging.mjs
//
// Optional: APP_URL (default: `terraform output -raw url` of infra/envs/staging), ADMIN_PASSWORD
// (default: read from the bootstrap admin secret in Secrets Manager with your AWS credentials),
// E2E_ENGINEER_EMAIL / E2E_MANAGER_EMAIL (defaults below; use the same as the GitHub variables).
//
// Creates: department and team "E2E"; the manager (MANAGER) and the engineer (ENGINEER, in that team,
// managed by the manager), registered through invitations with the given passwords; and the policy
// that allows K8S_NAMESPACE in DEVELOPMENT (at most 1 CPU, 1 Gi). Never prints a password or token.
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import path from "node:path";

const here = path.dirname(fileURLToPath(import.meta.url));
const stagingDir = path.join(here, "..", "infra", "envs", "staging");

function fail(message) {
  console.error(`ERROR: ${message}`);
  process.exit(1);
}

function required(name) {
  const value = process.env[name];
  if (!value) fail(`Set ${name} (see the comment at the top of this script).`);
  return value;
}

function terraformOutput(name) {
  console.log(`Reading the Terraform output "${name}"...`);
  try {
    return execFileSync("terraform", [`-chdir=${stagingDir}`, "output", "-raw", name],
      { encoding: "utf8", timeout: 120_000 }).trim();
  } catch {
    fail(`Could not read the Terraform output "${name}" of infra/envs/staging. Set it by hand instead.`);
  }
}

const appUrl = (process.env.APP_URL || terraformOutput("url")).replace(/\/+$/, "");
const adminEmail = required("ADMIN_EMAIL");
const engineer = {
  email: process.env.E2E_ENGINEER_EMAIL || "e2e-engineer@cloudforge.test",
  password: required("E2E_ENGINEER_PASSWORD"),
  displayName: "E2E Engineer",
  roles: ["ENGINEER"],
};
const manager = {
  email: process.env.E2E_MANAGER_EMAIL || "e2e-manager@cloudforge.test",
  password: required("E2E_MANAGER_PASSWORD"),
  displayName: "E2E Manager",
  roles: ["MANAGER"],
};
for (const user of [engineer, manager]) {
  if ([...user.password].length < 12) fail(`The password for ${user.email} needs at least 12 characters.`);
}
if (!/^https:\/\//.test(appUrl)) fail(`APP_URL must be an https URL, got ${appUrl}`);

function adminPassword() {
  if (process.env.ADMIN_PASSWORD) return process.env.ADMIN_PASSWORD;
  const secret = terraformOutput("bootstrap_admin_secret_name");
  console.log("Reading the admin password from Secrets Manager (not printed)...");
  try {
    return execFileSync("aws", ["secretsmanager", "get-secret-value", "--secret-id", secret,
      "--region", process.env.AWS_REGION || "ap-south-1", "--no-cli-pager",
      "--query", "SecretString", "--output", "text"], { encoding: "utf8", timeout: 60_000 }).trim();
  } catch {
    fail(`Could not read the admin password from Secrets Manager (${secret}). Set ADMIN_PASSWORD instead.`);
  }
}

async function call(method, route, { token, body } = {}) {
  const response = await fetch(`${appUrl}${route}`, {
    method,
    headers: {
      ...(body === undefined ? {} : { "Content-Type": "application/json" }),
      ...(token ? { Authorization: `Bearer ${token}` } : {}),
    },
    body: body === undefined ? undefined : JSON.stringify(body),
    signal: AbortSignal.timeout(30_000),
  }).catch((error) => fail(`${method} ${route}: ${error.name === "TimeoutError" ? "no answer within 30 s" : error.message}`));
  const text = await response.text();
  if (!response.ok) {
    // Error bodies are problem details; they never echo passwords or tokens.
    fail(`${method} ${route}: HTTP ${response.status} ${text.slice(0, 300)}`);
  }
  return text ? JSON.parse(text) : undefined;
}

async function login(email, password) {
  return (await call("POST", "/api/auth/login", { body: { email, password } })).accessToken;
}

console.log("Setting up the end-to-end fixtures in staging.");
const password = adminPassword();
console.log(`Signing in to ${appUrl} as the admin...`);
const token = await login(adminEmail, password);
console.log(`Signed in to ${appUrl} as the admin.`);

// Department and team.
const departments = (await call("GET", "/api/admin/departments?size=100", { token })).content;
const department = departments.find((d) => d.name === "E2E")
  ?? await call("POST", "/api/admin/departments", { token, body: { name: "E2E" } });
const teams = (await call("GET", `/api/admin/teams?departmentId=${department.id}&size=100`, { token })).content;
const team = teams.find((t) => t.name === "E2E")
  ?? await call("POST", "/api/admin/teams", { token, body: { departmentId: department.id, name: "E2E" } });
console.log("Department and team E2E: ready.");

async function findUser(email) {
  for (let page = 0; ; page += 1) {
    const result = await call("GET", `/api/admin/users?size=100&page=${page}`, { token });
    const user = result.content.find((u) => u.email.toLowerCase() === email.toLowerCase());
    if (user || page + 1 >= result.totalPages) return user;
  }
}

// ensureUser: registered, active, with exactly these roles, team and manager, and this password.
async function ensureUser(spec, managerId) {
  let user = await findUser(spec.email);
  if (!user) {
    const issued = await call("POST", "/api/admin/invitations", {
      token, body: { email: spec.email, roles: spec.roles, managerId, teamId: team.id },
    });
    await call("POST", "/api/auth/register", {
      body: { invitationToken: issued.token, displayName: spec.displayName, password: spec.password },
    });
    user = await findUser(spec.email);
    console.log(`${spec.email}: registered.`);
  } else {
    if (user.status !== "ACTIVE") await call("POST", `/api/admin/users/${user.id}/enable`, { token });
    if ([...user.roles].sort().join() !== [...spec.roles].sort().join()) {
      await call("PUT", `/api/admin/users/${user.id}/roles`, { token, body: { roles: spec.roles } });
    }
    if (user.teamId !== team.id) await call("PUT", `/api/admin/users/${user.id}/team`, { token, body: { teamId: team.id } });
    if ((user.managerId ?? null) !== (managerId ?? null)) {
      await call("PUT", `/api/admin/users/${user.id}/manager`, { token, body: { managerId: managerId ?? null } });
    }
    // Set the password to the given one (a one-time reset token, redeemed at once).
    const reset = await call("POST", `/api/admin/users/${user.id}/password-reset`, { token });
    await call("POST", "/api/auth/password-reset", { body: { token: reset.token, newPassword: spec.password } });
    console.log(`${spec.email}: updated (roles, team, manager, password).`);
  }
  await login(spec.email, spec.password); // proves the password works
  return user;
}

const managerUser = await ensureUser(manager, null);
await ensureUser(engineer, managerUser.id);

// The journey requests a namespace in DEVELOPMENT with 1 CPU and 1 Gi.
await call("PUT", "/api/admin/resource-types/K8S_NAMESPACE/policies/DEVELOPMENT", {
  token, body: { allowed: true, maxActivePerUser: null, constraints: { maxCpuCores: 1, maxMemoryGi: 1 } },
});
console.log("Policy K8S_NAMESPACE / DEVELOPMENT: allowed, max 1 CPU and 1 Gi.");
console.log("Done. The GitHub staging environment needs the same emails and passwords (e2e/README.md).");
