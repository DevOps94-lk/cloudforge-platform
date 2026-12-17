#!/usr/bin/env bash
# Fill the local Maven repository with every backend dependency (compile, runtime and test scope,
# with their POMs) so Trivy can scan pom.xml offline. Retries when Maven Central rate-limits the
# runner (HTTP 429).
#
#   .github/scripts/maven-resolve-with-retry.sh        (run from the repository root)
#
# Why `test-compile` and not `dependency:resolve`: the Maven cache is saved only by the backend job,
# whose `verify` never uses maven-dependency-plugin. `dependency:resolve` therefore had to download
# that plugin from Maven Central on every run; Central answered HTTP 429 and the job hit its timeout.
# `test-compile` resolves the same dependency set (the test classpath includes compile, runtime and
# test scope) using only plugins `verify` already uses, so with a cache saved by the backend job it
# needs no network at all. It costs a compile of the backend (well under a minute).
#
# Each attempt keeps what earlier attempts downloaded, so a retry only fetches what is still missing.
# Retries add -U: Maven records a failed download in the local repository ("This failure was cached
# in the local repository and resolution is not reattempted"), so without -U every retry repeats the
# first failure without contacting Maven Central. -U only re-checks what is missing (and snapshots);
# releases already downloaded are never fetched again.
set -euo pipefail

attempts=4
delay=30

cd backend
update=()
for attempt in $(seq 1 "$attempts"); do
  if ./mvnw --batch-mode --no-transfer-progress --quiet "${update[@]}" test-compile; then
    exit 0
  fi
  if [[ "$attempt" -lt "$attempts" ]]; then
    echo "::warning title=Maven dependency download failed::Attempt $attempt of $attempts failed (often HTTP 429 from Maven Central). Retrying in ${delay}s."
    sleep "$delay"
    delay=$((delay * 2))
    update=(--update-snapshots) # -U: re-attempt downloads that failed and were cached as failures
  fi
done

echo "::error title=Maven dependency download failed::All $attempts attempts failed. If the log shows HTTP 429, Maven Central is rate-limiting the runner; re-run the job later."
exit 1
