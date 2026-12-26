import { QueryClientProvider } from "@tanstack/react-query";
import { render, screen } from "@testing-library/react";
import { http, HttpResponse } from "msw";
import { describe, expect, it } from "vitest";

import { createQueryClient } from "@/lib/api/query-client";
import { apiUrl, server } from "@/test/server";

import { DeploymentInfo } from "./DeploymentInfo";

const SHA_A = "5102967fc523542920a44e88509633294893462f";
const SHA_B = "baef2031234567890abcdef1234567890abcdef1";

function renderPanel() {
  return render(
    <QueryClientProvider client={createQueryClient()}>
      <DeploymentInfo />
    </QueryClientProvider>,
  );
}

function serve(frontend: string, backend: string) {
  server.use(
    http.get("/version.json", () => HttpResponse.json({ revision: frontend })),
    http.get(apiUrl("/version"), () => HttpResponse.json({ revision: backend, startedAt: new Date().toISOString() })),
  );
}

describe("DeploymentInfo", () => {
  it("shows one short commit and a green dot when frontend and backend match", async () => {
    serve(SHA_A, SHA_A);
    renderPanel();

    expect(await screen.findByText("5102967")).toBeInTheDocument();
    expect(screen.getByTitle("Frontend and backend run the same commit")).toBeInTheDocument();
    expect(screen.getByText(/API started/)).toBeInTheDocument();
  });

  it("shows both commits and an amber dot while they differ, e.g. during a release", async () => {
    serve(SHA_A, SHA_B);
    renderPanel();

    expect(await screen.findByText("5102967 / baef203")).toBeInTheDocument();
    expect(screen.getByTitle("Frontend and backend run different commits")).toBeInTheDocument();
  });
});
