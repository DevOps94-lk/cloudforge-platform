#!/usr/bin/env bash
# Tests for the deployment scripts in .github/scripts, against mocked aws, docker and gh commands.
# No AWS account, registry or GitHub API is used: every external answer comes from files in a
# throwaway state directory, so success AND failure paths (access denied, missing images,
# unverified images, ECS rollbacks, timeouts …) can be exercised.
#
#   .github/scripts/tests/run-tests.sh        (from the repository root; needs bash, git, jq, openssl)
#
# Runs in CI in _workflow-lint.yml.
set -euo pipefail

repo_root=$(git rev-parse --show-toplevel)
scripts="$repo_root/.github/scripts"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

passed=0
failed=0
SHA=1111111111111111111111111111111111111111
OLD_SHA=2222222222222222222222222222222222222222
hex() { printf '%064d' "$1"; } # deterministic fake sha256 hex
D_BACKEND="sha256:$(hex 1)"
D_FRONTEND="sha256:$(hex 2)"

# ---- mocks ----------------------------------------------------------------------------------------
mockbin="$work/bin"
mkdir -p "$mockbin"

cat >"$mockbin/aws" <<'MOCK'
#!/usr/bin/env bash
# Mock AWS CLI. State lives in $MOCK_STATE.
set -euo pipefail
S="$MOCK_STATE"
arg() { local key="$1"; shift; while (($#)); do if [[ "$1" == "$key" ]]; then echo "$2"; return; fi; shift; done; }
echo "aws $*" >>"$S/calls"
case "$1 $2" in
  "ssm put-parameter")
    f="$S/receipt-$(basename "$(arg --name "$@")")"
    [[ ! -f "$f" ]] || exit 254
    arg --value "$@" >"$f" ;;
  "ssm get-parameter") cat "$S/receipt-$(basename "$(arg --name "$@")")" ;;
  "sts get-caller-identity") echo 123456789012 ;;
  "ecr get-login-password") echo mock-password ;;
  "ecr describe-images")
    [[ -f "$S/ecr-error" ]] && { cat "$S/ecr-error" >&2; exit 254; }
    repo=$(arg --repository-name "$@"); ids=$(arg --image-ids "$@")
    case "$ids" in
      imageTag=*)
        f="$S/ecr/$repo/${ids#imageTag=}"
        [[ -f "$f" ]] || { echo "An error occurred (ImageNotFoundException) when calling the DescribeImages operation: not found" >&2; exit 254; }
        cat "$f" ;;
      imageDigest=*)
        d="${ids#imageDigest=}"
        tags=$(grep -lx "$d" "$S/ecr/$repo"/* 2>/dev/null | xargs -rn1 basename | jq -R . | jq -sc .)
        echo "${tags:-[]}" ;;
    esac ;;
  "ecr batch-get-image")
    repo=$(arg --repository-name "$@"); ids=$(arg --image-ids "$@")
    f="$S/manifests/${ids#imageDigest=}"
    [[ -f "$f" ]] || { echo "An error occurred (ImageNotFoundException)" >&2; exit 254; }
    cat "$f" ;;
  "ecs describe-services")
    svc=$(arg --services "$@"); d="$S/ecs/$svc"
    [[ -f "$S/ecs-error" ]] && { cat "$S/ecs-error" >&2; exit 254; }
    if [[ ! -d "$d" ]]; then
      echo '{"services":[],"failures":[{"arn":"x","reason":"MISSING"}]}'; exit 0
    fi
    current=$(cat "$d/current"); pending=$(cat "$d/pending" 2>/dev/null || echo "$current")
    behaviour=$(cat "$d/behaviour" 2>/dev/null || echo complete)
    [[ "$pending" == "$current" ]] && behaviour=complete
    case "$behaviour" in
      complete) primary="$pending"; state=COMPLETED; echo "$pending" >"$d/current" ;;
      rollback) primary="$current"; state=COMPLETED; rm -f "$d/pending" ;;
      fail)     primary="$pending"; state=FAILED ;;
      never)    primary="$pending"; state=IN_PROGRESS ;;
    esac
    jq -n --arg td "$primary" --arg state "$state" \
      '{failures: [], services: [{status: "ACTIVE", taskDefinition: $td,
        deployments: [{status: "PRIMARY", taskDefinition: $td, rolloutState: $state, runningCount: 1, desiredCount: 1}]}]}' ;;
  "ecs describe-task-definition")
    td=$(arg --task-definition "$@"); key="${td##*/}"; key="${key%%:*}"
    if [[ "$td" == *:* && "$td" == arn:* ]]; then f="$S/td/by-arn/$(basename "$td")"; else f="$S/td/$key.json"; fi
    [[ -f "$f" ]] || { echo "An error occurred (ClientException) Unable to describe task definition." >&2; exit 254; }
    cat "$f" ;;
  "ecs register-task-definition")
    input=$(arg --cli-input-json "$@"); family=$(jq -r .family <<<"$input")
    n=$(( $(cat "$S/td/$family.rev" 2>/dev/null || echo 1) + 1 )); echo "$n" >"$S/td/$family.rev"
    arn="arn:aws:ecs:ap-south-1:123456789012:task-definition/$family:$n"
    jq -c . <<<"$input" >"$S/registered-$family.json"
    out=$(jq --arg arn "$arn" '{taskDefinition: (del(.tags) + {taskDefinitionArn: $arn})}' <<<"$input")
    mkdir -p "$S/td/by-arn"; echo "$out" >"$S/td/by-arn/$family:$n"; echo "$out" ;;
  "ecs update-service")
    svc=$(arg --service "$@"); td=$(arg --task-definition "$@")
    echo "$svc $td" >>"$S/updates"
    echo "$td" >"$S/ecs/$svc/pending"
    echo "arn:aws:ecs:ap-south-1:123456789012:service/x/$svc" ;;
  *) echo "mock aws: unexpected call: $*" >&2; exit 99 ;;
esac
MOCK

cat >"$mockbin/docker" <<'MOCK'
#!/usr/bin/env bash
# Mock docker. A fake image tar holds "id=<image id>" and "revision=<commit>" lines.
set -euo pipefail
S="$MOCK_STATE"
echo "docker $*" >>"$S/calls"
case "$1" in
  login) cat >/dev/null; echo "Login Succeeded" ;;
  load)
    tar="$3"; grep -q '^corrupt' "$tar" && { echo "invalid tar header" >&2; exit 1; }
    ref=$(sed -n 's/^ref=//p' "$tar"); mkdir -p "$S/images"; cp "$tar" "$S/images/$(echo "$ref" | tr '/:' '__')"
    echo "Loaded image: $ref" ;;
  image)
    # docker image inspect --format <fmt> <ref>
    ref="$5"; f="$S/images/$(echo "$ref" | tr '/:' '__')"
    [[ -f "$f" ]] || { echo "Error: No such image: $ref" >&2; exit 1; }
    case "$4" in
      *Id*) sed -n 's/^id=//p' "$f" ;;
      *revision*) sed -n 's/^revision=//p' "$f" ;;
    esac ;;
  tag) src=$(echo "$2" | tr '/:' '__'); cp "$S/images/$src" "$S/images/$(echo "$3" | tr '/:' '__')" ;;
  push)
    [[ -f "$S/push-error" ]] && { echo "denied: not authorized" >&2; exit 1; }
    ref="$2"; repo="${ref#*/}"; repo="${repo%%:*}"; tag="${ref##*:}"
    f="$S/images/$(echo "$ref" | tr '/:' '__')"
    id=$(sed -n 's/^id=//p' "$f")
    digest=$(cat "$S/push-digest-$repo")
    mkdir -p "$S/ecr/$repo" "$S/manifests"; echo "$digest" >"$S/ecr/$repo/$tag"
    config=$(cat "$S/push-config-$repo" 2>/dev/null || echo "$id")
    jq -n --arg c "$config" '{schemaVersion: 2, mediaType: "application/vnd.oci.image.manifest.v1+json", config: {digest: $c}}' >"$S/manifests/$digest"
    echo "$tag: digest: $digest" ;;
  *) echo "mock docker: unexpected call: $*" >&2; exit 99 ;;
esac
MOCK

cat >"$mockbin/gh" <<'MOCK'
#!/usr/bin/env bash
# Mock gh attestation verify: $MOCK_STATE/attested/<repo>@<digest> holds "<subject-name> <commit>".
set -euo pipefail
S="$MOCK_STATE"
echo "gh $*" >>"$S/calls"
[[ "$1 $2" == "attestation verify" ]] || { echo "mock gh: unexpected call: $*" >&2; exit 99; }
ref="${3#oci://}"; repo="${ref#*/}"; source_digest=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do [[ "${args[i]}" == --source-digest ]] && source_digest="${args[i+1]}"; done
f="$S/attested/$(echo "$repo" | tr '/:' '__')"
[[ -f "$f" ]] || { echo "Error: no attestations found" >&2; exit 1; }
read -r name commit <"$f"
[[ "$commit" == "$source_digest" ]] || { echo "Error: verifying with issuer: source digest mismatch" >&2; exit 1; }
digest="${ref##*@sha256:}"
jq -n --arg name "$name" --arg d "$digest" '[{verificationResult: {statement: {subject: [{name: $name, digest: {sha256: $d}}]}}}]'
MOCK
chmod +x "$mockbin"/*

# ---- harness --------------------------------------------------------------------------------------
# new_state: a fresh mock world in $MOCK_STATE.
new_state() {
  export MOCK_STATE="$work/state-$((passed + failed))"
  rm -rf "$MOCK_STATE"
  mkdir -p "$MOCK_STATE"/{ecr/cloudforge-backend,ecr/cloudforge-frontend,manifests,attested,td,images}
  : >"$MOCK_STATE/calls"
  export RUNNER_TEMP="$MOCK_STATE/runner" GITHUB_OUTPUT="$MOCK_STATE/output" GITHUB_STEP_SUMMARY="$MOCK_STATE/summary"
  mkdir -p "$RUNNER_TEMP"
  : >"$GITHUB_OUTPUT"
}
# in_ecr <repo> <tag> <digest> [attested-subject-name] [attested-commit]
in_ecr() {
  echo "$3" >"$MOCK_STATE/ecr/$1/$2"
  if [[ $# -ge 4 ]]; then echo "$4 $5" >"$MOCK_STATE/attested/$(echo "$1@$3" | tr '/:' '__')"; fi
}
# artifact <component> <image-id> <revision>
artifact() {
  mkdir -p "$MOCK_STATE/artifacts/$1-image-$SHA"
  printf 'ref=cloudforge-%s:ci-%s\nid=%s\nrevision=%s\n' "$1" "$SHA" "$2" "$3" >"$MOCK_STATE/artifacts/$1-image-$SHA/image.tar"
}

# run <name> <expected-exit: 0|nonzero> <command...>: runs with the mocks first on PATH.
run() {
  local name="$1" expect="$2" status=0
  shift 2
  current="$name"
  output=$(PATH="$mockbin:$PATH" AWS_REGION=ap-south-1 GH_TOKEN=mock GITHUB_REPOSITORY=DevOps94-lk/cloudforge-platform \
    DEPLOY_POLL_INTERVAL=0 "$@" 2>&1) || status=$?
  if [[ "$expect" == 0 && "$status" -ne 0 ]] || [[ "$expect" != 0 && "$status" -eq 0 ]]; then
    fail_test "expected exit $expect, got $status"
    return 0
  fi
}
fail_test() {
  echo "❌ $current: $1"
  printf '%s\n' "$output" | sed 's/^/     | /' | tail -n 25
  failed=$((failed + 1))
  current=""
}
expect_output() { [[ -z "$current" ]] || grep -qF -- "$1" <<<"$output" || fail_test "output lacks: $1"; }
expect_file() { [[ -z "$current" ]] || grep -qF -- "$2" "$1" 2>/dev/null || fail_test "$(basename "$1") lacks: $2"; }
expect_no_call() { [[ -z "$current" ]] || ! grep -qF -- "$1" "$MOCK_STATE/calls" || fail_test "unexpected call: $1"; }
done_test() { if [[ -n "$current" ]]; then echo "✅ $current"; passed=$((passed + 1)); fi; }

# ---- ecr-push-images.sh ---------------------------------------------------------------------------
push() { run "$1" "$2" "$scripts/ecr-push-images.sh" "$SHA" "$MOCK_STATE/artifacts"; }

new_state
artifact backend "sha256:$(hex 11)" "$SHA"; artifact frontend "sha256:$(hex 12)" "$SHA"
echo "$D_BACKEND" >"$MOCK_STATE/push-digest-cloudforge-backend"; echo "$D_FRONTEND" >"$MOCK_STATE/push-digest-cloudforge-frontend"
push "push: new images are pushed and listed for attestation" 0
expect_file "$RUNNER_TEMP/image-digests.txt" "$(hex 1)  cloudforge-backend"
expect_file "$RUNNER_TEMP/image-digests.txt" "$(hex 2)  cloudforge-frontend"
expect_file "$GITHUB_OUTPUT" "attest=true"
done_test

new_state
artifact frontend "sha256:$(hex 12)" "$SHA"
push "push: a missing artifact fails" nonzero
expect_output "Missing image artifact"
expect_no_call "docker push"
done_test

new_state
in_ecr cloudforge-backend "$SHA" "$D_BACKEND" cloudforge-backend "$SHA"
in_ecr cloudforge-frontend "$SHA" "$D_FRONTEND" cloudforge-frontend "$SHA"
push "push: existing tags with valid provenance are reused, not re-attested" 0
expect_file "$GITHUB_OUTPUT" "attest=false"
expect_no_call "docker push"
[[ -z "$current" || ! -s "$RUNNER_TEMP/image-digests.txt" ]] || fail_test "reused images must not be attested again"
done_test

new_state
in_ecr cloudforge-backend "$SHA" "$D_BACKEND" # exists, no attestation
push "push: an existing tag without provenance fails closed" nonzero
expect_output "Unverified existing image"
expect_no_call "docker push"
[[ -z "$current" || ! -s "$RUNNER_TEMP/image-digests.txt" ]] || fail_test "an unverified image must never be attested"
done_test

new_state
in_ecr cloudforge-backend "$SHA" "$D_BACKEND" cloudforge-backend "$OLD_SHA" # provenance of another commit
push "push: an existing tag with another commit's provenance fails closed" nonzero
expect_output "Unverified existing image"
done_test

new_state
echo "An error occurred (AccessDeniedException) when calling the DescribeImages operation: not authorized" >"$MOCK_STATE/ecr-error"
artifact backend "sha256:$(hex 11)" "$SHA"
push "push: AWS access denied is an error, not a missing image" nonzero
expect_output "AccessDeniedException"
expect_no_call "docker load"
done_test

new_state
artifact backend "sha256:$(hex 11)" "$SHA"; artifact frontend "sha256:$(hex 12)" "$SHA"
echo "$D_BACKEND" >"$MOCK_STATE/push-digest-cloudforge-backend"
echo "sha256:$(hex 99)" >"$MOCK_STATE/push-config-cloudforge-backend" # registry holds something else
push "push: a registry manifest that is not the tested image fails" nonzero
expect_output "Pushed image differs"
done_test

new_state
artifact backend "sha256:$(hex 11)" "$OLD_SHA"
push "push: an artifact built from another commit fails" nonzero
expect_output "was built from '$OLD_SHA'"
expect_no_call "docker push"
done_test

new_state
artifact backend "sha256:$(hex 11)" "$SHA"
echo corrupt >"$MOCK_STATE/artifacts/backend-image-$SHA/image.tar"
push "push: a docker load failure fails" nonzero
expect_output "docker load failed"
done_test

new_state
artifact backend "sha256:$(hex 11)" "$SHA"
touch "$MOCK_STATE/push-error"
push "push: a docker push failure fails" nonzero
expect_output "docker push failed"
done_test

new_state
echo "not-a-digest" >"$MOCK_STATE/ecr/cloudforge-backend/$SHA"
push "push: an invalid digest from ECR fails" nonzero
expect_output "Invalid image digest"
done_test

new_state
in_ecr cloudforge-backend "$SHA" "$D_BACKEND"
in_ecr cloudforge-frontend "$SHA" "$D_FRONTEND" cloudforge-frontend "$SHA"
artifact backend "sha256:$(hex 11)" "$SHA"
echo "$D_BACKEND" >"$MOCK_STATE/push-digest-cloudforge-backend"
push "retry: an independent push reproduces the interrupted manifest" 0
expect_file "$RUNNER_TEMP/image-digests.txt" "$(hex 1)  cloudforge-backend"
done_test

echo "sha256:$(hex 99)" >"$MOCK_STATE/push-digest-cloudforge-backend"
push "retry: a different manifest is refused" nonzero
expect_output "differs from the tested manifest"
done_test

new_state
receipt() {
  run "$1" "$2" env IMAGE_TAG="$SHA" BACKEND="$D_BACKEND" FRONTEND="${4:-$D_FRONTEND}" \
    bash "$scripts/staging-receipt.sh" "$3"
}
receipt "promotion: unstaged release is refused" nonzero check; done_test
receipt "promotion: staging records a successful release" 0 record; done_test
receipt "promotion: staging can retry the same release" 0 record; done_test
receipt "promotion: production accepts the staged pair" 0 check; done_test
receipt "promotion: production rejects a different pair" nonzero check "$D_BACKEND"; done_test
receipt "promotion: staging cannot overwrite an existing receipt" nonzero record "$D_BACKEND"; done_test

# ---- verify-image-provenance.sh ---------------------------------------------------------------------
verify() { run "$1" "$2" "$scripts/verify-image-provenance.sh" "$SHA"; }

new_state
in_ecr cloudforge-backend "$SHA" "$D_BACKEND" cloudforge-backend "$SHA"
in_ecr cloudforge-frontend "$SHA" "$D_FRONTEND" cloudforge-frontend "$SHA"
verify "verify: valid provenance yields the digests" 0
expect_file "$GITHUB_OUTPUT" "backend-digest=$D_BACKEND"
expect_file "$GITHUB_OUTPUT" "frontend-digest=$D_FRONTEND"
expect_file "$MOCK_STATE/calls" "--signer-workflow DevOps94-lk/cloudforge-platform/.github/workflows/_publish.yml"
expect_file "$MOCK_STATE/calls" "--source-ref refs/heads/main --source-digest $SHA --deny-self-hosted-runners"
done_test

new_state
in_ecr cloudforge-backend "$SHA" "$D_BACKEND" cloudforge-frontend "$SHA" # signed for another repository
in_ecr cloudforge-frontend "$SHA" "$D_FRONTEND" cloudforge-frontend "$SHA"
verify "verify: provenance naming another repository is refused" nonzero
expect_output "does not name cloudforge-backend"
done_test

new_state
in_ecr cloudforge-backend "$SHA" "$D_BACKEND" cloudforge-backend "$SHA"
verify "verify: a missing image is refused" nonzero
expect_output "cloudforge-frontend:$SHA does not exist"
done_test

new_state
in_ecr cloudforge-backend "$SHA" "$D_BACKEND"
verify "verify: an image without provenance is refused" nonzero
expect_output "Unverified image"
done_test

# ---- ecs-deploy.sh ----------------------------------------------------------------------------------
# ecs_world [backend-image-tag]: two services on revision 1, task definitions with tags.
ecs_world() {
  local running="${1:-$OLD_SHA}" c
  for c in backend frontend; do
    mkdir -p "$MOCK_STATE/ecs/$c"
    echo "arn:aws:ecs:ap-south-1:123456789012:task-definition/cloudforge-staging-$c:1" >"$MOCK_STATE/ecs/$c/current"
    jq -n --arg c "$c" --arg image "123456789012.dkr.ecr.ap-south-1.amazonaws.com/cloudforge-$c:$running" '{
      taskDefinition: {taskDefinitionArn: "arn:aws:ecs:ap-south-1:123456789012:task-definition/cloudforge-staging-\($c):1",
        family: "cloudforge-staging-\($c)", revision: 1, status: "ACTIVE", cpu: "256", memory: "512",
        containerDefinitions: [{name: $c, image: $image, essential: true}, {name: "log-router", image: "fluent-bit:3"}]},
      tags: [{key: "Project", value: "cloudforge"}, {key: "aws:cloudformation:stack-name", value: "x"}]}' \
      >"$MOCK_STATE/td/cloudforge-staging-$c.json"
    mkdir -p "$MOCK_STATE/td/by-arn"; cp "$MOCK_STATE/td/cloudforge-staging-$c.json" "$MOCK_STATE/td/by-arn/cloudforge-staging-$c:1"
  done
}
deploy() {
  local name="$1" expect="$2"
  shift 2
  run "$name" "$expect" env BACKEND_IMAGE_DIGEST="$D_BACKEND" FRONTEND_IMAGE_DIGEST="$D_FRONTEND" "$@" \
    "$scripts/ecs-deploy.sh" staging "$SHA"
}

new_state; ecs_world
deploy "deploy: both services roll out by digest" 0
expect_file "$MOCK_STATE/registered-cloudforge-staging-backend.json" "cloudforge-backend@$D_BACKEND"
expect_file "$MOCK_STATE/registered-cloudforge-staging-backend.json" '"key":"Project"'
[[ -z "$current" ]] || ! grep -q 'aws:cloudformation' "$MOCK_STATE/registered-cloudforge-staging-backend.json" || fail_test "aws:* tags must be dropped"
[[ -z "$current" ]] || jq -e '.containerDefinitions[] | select(.name == "log-router") | .image == "fluent-bit:3"' \
  "$MOCK_STATE/registered-cloudforge-staging-backend.json" >/dev/null || fail_test "other containers must be unchanged"
expect_file "$MOCK_STATE/updates" "frontend arn:aws:ecs:ap-south-1:123456789012:task-definition/cloudforge-staging-frontend:2"
expect_file "$GITHUB_STEP_SUMMARY" "✅ healthy"
done_test

# Simulate cancellation after the backend completed. A retry must finish the frontend.
new_state; ecs_world
active="$MOCK_STATE/td/by-arn/cloudforge-staging-backend:1"
jq --arg d "$D_BACKEND" '.taskDefinition.containerDefinitions[0].image |= (split(":")[0] + "@" + $d)' \
  "$active" >"$MOCK_STATE/backend-active"
mv "$MOCK_STATE/backend-active" "$active"
in_ecr cloudforge-backend "$SHA" "$D_BACKEND"
deploy "retry: resume after a backend-only rollout" 0 DEPLOY_MODE=automatic
expect_no_call "update-service --cluster cloudforge-staging --service backend"
expect_file "$MOCK_STATE/updates" "frontend arn"
done_test

new_state; ecs_world; rm -rf "$MOCK_STATE/ecs/frontend"
deploy "deploy: a missing service fails before any change" nonzero
expect_output "ECS service not found"
done_test

new_state; ecs_world
jq '.taskDefinition.containerDefinitions[0].name = "api"' "$MOCK_STATE/td/cloudforge-staging-backend.json" >"$MOCK_STATE/x" \
  && mv "$MOCK_STATE/x" "$MOCK_STATE/td/cloudforge-staging-backend.json"
deploy "deploy: a task definition without the expected container fails" nonzero
expect_output "exactly one container named backend, found 0"
expect_no_call "register-task-definition"
done_test

new_state; ecs_world
echo rollback >"$MOCK_STATE/ecs/frontend/behaviour"
deploy "deploy: a circuit-breaker rollback of frontend restores backend too" nonzero
expect_output "frontend rolled back"
expect_file "$MOCK_STATE/updates" "backend arn:aws:ecs:ap-south-1:123456789012:task-definition/cloudforge-staging-backend:1"
expect_output "Database not rolled back"
done_test

new_state; ecs_world
echo never >"$MOCK_STATE/ecs/backend/behaviour"
deploy "deploy: a rollout that never completes times out and is rolled back" nonzero DEPLOY_ROLLOUT_TIMEOUT=1
expect_output "backend deployment timed out"
expect_file "$MOCK_STATE/updates" "backend arn:aws:ecs:ap-south-1:123456789012:task-definition/cloudforge-staging-backend:1"
expect_no_call "--service frontend"
done_test

new_state; ecs_world
echo fail >"$MOCK_STATE/ecs/backend/behaviour"
deploy "deploy: a FAILED rollout fails" nonzero
expect_output "Rollout state FAILED"
done_test

new_state; ecs_world
echo "An error occurred (AccessDeniedException) when calling the DescribeServices operation" >"$MOCK_STATE/ecs-error"
deploy "deploy: an ECS API error is reported, not mistaken for a rollback" nonzero
expect_output "AccessDeniedException"
done_test

new_state; ecs_world
deploy "deploy: an unverified (empty) digest is refused" nonzero FRONTEND_IMAGE_DIGEST=
expect_output "FRONTEND_IMAGE_DIGEST must be a verified sha256 digest"
expect_no_call "aws sts"
done_test

# Automatic mode needs real history: a repository where OLD_SHA… is replaced by real commits.
history="$work/history"
git init -q "$history"
git -C "$history" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m one
first=$(git -C "$history" rev-parse HEAD)
git -C "$history" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m two
second=$(git -C "$history" rev-parse HEAD)

new_state; ecs_world "$second"
SHA_SAVED="$SHA"; SHA="$first"
( cd "$history" && deploy "deploy: automatic mode never moves back to an older commit" 0 DEPLOY_MODE=automatic
  expect_file "$GITHUB_OUTPUT" "superseded=true"
  expect_output "already runs $second, which is newer than $first"
  expect_no_call "register-task-definition"
  done_test
  echo "$passed $failed" >"$work/counts" )
read -r passed failed <"$work/counts"

new_state; ecs_world "$second"
( cd "$history" && run "deploy: manual mode may deploy an older commit (rollback)" 0 \
    env BACKEND_IMAGE_DIGEST="$D_BACKEND" FRONTEND_IMAGE_DIGEST="$D_FRONTEND" DEPLOY_MODE=manual \
    "$scripts/ecs-deploy.sh" staging "$first"
  expect_no_call "describe-images"
  expect_file "$MOCK_STATE/updates" "backend arn"
  done_test
  echo "$passed $failed" >"$work/counts" )
read -r passed failed <"$work/counts"
SHA="$SHA_SAVED"

# ---- smoke-test-backend-image.sh --------------------------------------------------------------------
smoke_mock="$work/smoke-bin"
mkdir -p "$smoke_mock"
cat >"$smoke_mock/docker" <<'MOCK'
#!/usr/bin/env bash
# PostgreSQL never becomes ready.
case "$1" in
  exec) exit 2 ;;
  logs) echo "FATAL: could not start: password=${SECRET_IN_LOG:-}" ;;
  *) echo "mock-id" ;;
esac
MOCK
chmod +x "$smoke_mock/docker"
current="smoke: PostgreSQL that never becomes ready fails clearly"
output=$(PATH="$smoke_mock:$PATH" POSTGRES_TIMEOUT=2 "$scripts/smoke-test-backend-image.sh" cloudforge-backend:test 2>&1) && fail_test "expected a failure"
expect_output "PostgreSQL did not become ready within 2s"
expect_output "---- postgres logs ----"
done_test

echo
echo "$passed passed, $failed failed"
[[ "$failed" -eq 0 ]]
