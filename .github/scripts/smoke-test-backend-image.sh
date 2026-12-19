#!/usr/bin/env bash
# Smoke test for the production backend image: start it the way production should run it
# (read-only root filesystem, no capabilities, no-new-privileges, non-root, memory limit,
# configuration only from environment variables) next to a throwaway PostgreSQL, and check that it
# really works end to end: Flyway migrates an empty database, the readiness and liveness probes
# report UP, security is active, and the bootstrap admin can log in and call an authenticated
# endpoint.
#
#   .github/scripts/smoke-test-backend-image.sh cloudforge-backend:<tag>
#
# Every credential is random and lives only for this run; logs are printed with them masked. No
# real database is ever used. Ports are picked by Docker, so parallel runs can't collide.
#
# Tunables: POSTGRES_IMAGE, POSTGRES_TIMEOUT (seconds, default 60), STARTUP_TIMEOUT (default 180).
set -euo pipefail

image="${1:?usage: $0 <image>}"
postgres_image="${POSTGRES_IMAGE:-postgres:17.11-alpine@sha256:266d3c257594e195b309ae9d1805e54c788f1d7b375f56bf6c367aac6c917e7b}"
postgres_timeout="${POSTGRES_TIMEOUT:-60}"
startup_timeout="${STARTUP_TIMEOUT:-180}"
id="cf-smoke-$$"
failures=0

db_password=$(openssl rand -hex 16)
jwt_secret=$(openssl rand -base64 32)
admin_email="smoke-admin@example.com"
admin_password="Smoke-$(openssl rand -hex 12)"

# Print a container's recent log lines with this run's secrets masked.
masked_logs() {
  docker logs "$1" 2>&1 | tail -n "${2:-80}" \
    | sed -e "s|$db_password|***|g" -e "s|$admin_password|***|g" -e "s|$jwt_secret|***|g" || true
}

cleanup() {
  local status=$?
  if [[ "$status" -ne 0 || "$failures" -ne 0 ]]; then
    echo "---- postgres logs ----"
    masked_logs "$id-db" 30
    echo "---- backend logs ----"
    masked_logs "$id-app" 80
  fi
  docker rm -f "$id-app" "$id-db" >/dev/null 2>&1 || true
  docker network rm "$id" >/dev/null 2>&1 || true
}
trap cleanup EXIT
trap 'exit 130' INT TERM

check() { # check <description> <command...>
  local description="$1"
  shift
  if "$@"; then
    echo "✅ $description"
  else
    echo "::error title=Backend image smoke test::$description"
    failures=$((failures + 1))
  fi
}
fail() { echo "::error title=Backend image smoke test::$1"; exit 1; }

# HTTP helpers. "|| true": a failed request shows up as status 000 / empty body.
status() { curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$@" || true; }
body() { curl -s --max-time 10 "$@" || true; }
# health_up <path>: the actuator endpoint answers {"status":"UP"}.
health_up() { [[ "$(body "$base$1" | jq -r '.status // empty' 2>/dev/null)" == UP ]]; }

docker network create "$id" >/dev/null
docker run -d --name "$id-db" --network "$id" \
  -e POSTGRES_DB=cloudforge -e POSTGRES_USER=cloudforge -e POSTGRES_PASSWORD="$db_password" \
  "$postgres_image" >/dev/null

# PostgreSQL must accept connections before the backend starts; otherwise every later failure would
# be misleading.
deadline=$((SECONDS + postgres_timeout))
until docker exec "$id-db" pg_isready -U cloudforge -d cloudforge >/dev/null 2>&1; do
  ((SECONDS < deadline)) || fail "PostgreSQL did not become ready within ${postgres_timeout}s"
  sleep 1
done
echo "PostgreSQL is ready."

docker run -d --name "$id-app" --network "$id" \
  --read-only --tmpfs /tmp \
  --cap-drop ALL --security-opt no-new-privileges \
  --memory 768m \
  -p "127.0.0.1::8080" \
  -e CLOUDFORGE_DB_URL="jdbc:postgresql://$id-db:5432/cloudforge" \
  -e CLOUDFORGE_DB_USERNAME=cloudforge \
  -e CLOUDFORGE_DB_PASSWORD="$db_password" \
  -e CLOUDFORGE_JWT_SECRET="$jwt_secret" \
  -e CLOUDFORGE_BOOTSTRAP_ADMIN_EMAIL="$admin_email" \
  -e CLOUDFORGE_BOOTSTRAP_ADMIN_PASSWORD="$admin_password" \
  -e CLOUDFORGE_BOOTSTRAP_ADMIN_DISPLAY_NAME="Smoke Test Admin" \
  "$image" >/dev/null
host_port=$(docker port "$id-app" 8080/tcp | head -n 1)
base="http://${host_port}"
echo "Backend listening on $base"

# Spring Boot + Flyway on an empty database: usually 10-20 s.
ready=false
deadline=$((SECONDS + startup_timeout))
while ((SECONDS < deadline)); do
  if [[ "$(docker inspect --format '{{.State.Running}}' "$id-app")" != true ]]; then
    echo "The backend container exited during startup (exit code $(docker inspect --format '{{.State.ExitCode}}' "$id-app"))."
    break
  fi
  if health_up /actuator/health/readiness; then
    ready=true
    break
  fi
  sleep 2
done

check "starts and reports ready within ${startup_timeout}s (/actuator/health/readiness = UP)" test "$ready" = true
if [[ "$ready" == true ]]; then
  check "liveness probe is UP" health_up /actuator/health/liveness
  check "runs as the unprivileged user (uid 10001)" test "$(docker exec "$id-app" id -u)" = 10001
  check "API requires authentication (/api/users/me without a token → 401)" test "$(status "$base/api/users/me")" = 401
  check "API docs are disabled outside the local profile (/v3/api-docs → not 200)" \
    test "$(status "$base/v3/api-docs")" != 200

  # The request body is built by jq, so the generated password is always valid JSON.
  credentials=$(jq -cn --arg email "$admin_email" --arg password "$admin_password" '{email: $email, password: $password}')
  token=$(body -H 'Content-Type: application/json' -d "$credentials" "$base/api/auth/login" \
    | jq -r '.accessToken // empty' 2>/dev/null || true)
  check "bootstrap admin can log in (POST /api/auth/login → access token)" test -n "$token"
  if [[ -n "$token" ]]; then
    check "authenticated call works (/api/users/me with the token → 200)" \
      test "$(status -H "Authorization: Bearer $token" "$base/api/users/me")" = 200
  fi
  check "no ERROR lines in the startup log" test -z "$(docker logs "$id-app" 2>&1 | grep ' ERROR ' || true)"
fi

if [[ "$failures" -ne 0 ]]; then
  echo "$failures check(s) failed."
  exit 1
fi
echo "Backend image smoke test passed."
