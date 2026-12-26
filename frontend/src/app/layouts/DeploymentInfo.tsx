import { useQuery } from "@tanstack/react-query";
import { GitCommitHorizontal } from "lucide-react";

import { api } from "@/lib/api/client";
import { formatRelative } from "@/lib/utils/format";
import { cn } from "@/lib/utils/cn";

interface BackendVersion {
  revision: string;
  startedAt?: string;
}

/** Same files the deploy pipeline checks: /version.json (this frontend image) and /api/version. */
async function fetchVersions() {
  const [frontend, backend] = await Promise.all([
    fetch("/version.json", { cache: "no-store" })
      .then((response) => (response.ok ? (response.json() as Promise<{ revision: string }>) : null))
      .catch(() => null),
    api.get<BackendVersion>("/version").then((response) => response.data),
  ]);
  return { frontend: frontend?.revision ?? "local", backend };
}

const short = (revision: string) => (/^[0-9a-f]{40}$/.test(revision) ? revision.slice(0, 7) : revision);

/**
 * Which commit the frontend and the backend run, and when the backend started. During a blue/green
 * release the two can briefly differ; that shows as an amber dot instead of a green one.
 */
export function DeploymentInfo() {
  const { data } = useQuery({ queryKey: ["deployment-version"], queryFn: fetchVersions, refetchInterval: 60_000 });
  if (!data) return null;

  const inSync = data.frontend === data.backend.revision;
  return (
    <div className="border-t px-4 py-3 text-[11px] text-muted-foreground" aria-label="Deployed version">
      <div className="flex items-center gap-1.5">
        <span
          className={cn("size-2 rounded-full", inSync ? "bg-emerald-500" : "bg-amber-500")}
          title={inSync ? "Frontend and backend run the same commit" : "Frontend and backend run different commits"}
          aria-hidden
        />
        <GitCommitHorizontal className="size-3.5" aria-hidden />
        <span className="font-mono">
          {inSync ? short(data.frontend) : `${short(data.frontend)} / ${short(data.backend.revision)}`}
        </span>
      </div>
      {data.backend.startedAt ? <div className="mt-0.5">API started {formatRelative(data.backend.startedAt)}</div> : null}
    </div>
  );
}
