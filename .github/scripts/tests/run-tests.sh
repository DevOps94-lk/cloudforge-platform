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
    # ecs/<svc>/current: task definition serving traffic; ecs/<svc>/deployment: current deployment.
    svc=$(arg --services "$@"); d="$S/ecs/$svc"
    [[ -f "$S/ecs-error" ]] && { cat "$S/ecs-error" >&2; exit 254; }
    if [[ ! -d "$d" ]]; then
      echo '{"services":[],"failures":[{"arn":"x","reason":"MISSING"}]}'; exit 0
    fi
    # ecs/<svc>/strategy (default BLUE_GREEN), bake (minutes, default 0), alarms-off (no rollback alarm),
    # desired (desiredCount, default 1), tag (the DesiredCount tag Terraform sets, default 1; no-tag:
    # none). Tags come back only with --include TAGS, like ECS. runningCount follows desiredCount at
    # once, unless drain (N: one task keeps running for N more describes) or stuck (never stops).
    running=$(cat "$d/desired" 2>/dev/null || echo 1)
    if [[ -f "$d/stuck" ]]; then running=1
    elif [[ "$running" == 0 && -s "$d/drain" && "$(cat "$d/drain")" -gt 0 ]]; then
      running=$((running > 0 ? running : 1)); echo $(($(cat "$d/drain") - 1)) >"$d/drain"
    fi
    # Like ECS, the deployment update-service started shows up a moment later: the first describe
    # after update-service (ecs/<svc>/lag, or ecs/<svc>/never-recorded for every describe) still
    # shows the earlier one.
    dep=$(cat "$d/deployment" 2>/dev/null || true)
    if [[ -f "$d/never-recorded" ]]; then dep=$(cat "$d/deployment-before" 2>/dev/null || true)
    elif [[ -f "$d/lag" ]]; then dep=$(cat "$d/deployment-before" 2>/dev/null || true); rm -f "$d/lag"; fi
    jq -n --arg td "$(cat "$d/current")" --arg dep "$dep" \
      --arg strategy "$(cat "$d/strategy" 2>/dev/null || echo BLUE_GREEN)" \
      --arg bake "$(cat "$d/bake" 2>/dev/null || echo 0)" --arg svc "$svc" \
      --argjson alarm "$([[ -f "$d/alarms-off" ]] && echo false || echo true)" \
      --argjson desired "$(cat "$d/desired" 2>/dev/null || echo 1)" --argjson running "$running" \
      --arg tag "$(cat "$d/tag" 2>/dev/null || echo 1)" \
      --argjson tags "$([[ "$(arg --include "$@")" == TAGS && ! -f "$d/no-tag" ]] && echo true || echo false)" \
      '{failures: [], services: [{status: "ACTIVE", taskDefinition: $td, desiredCount: $desired,
        runningCount: $running, pendingCount: 0,
        loadBalancers: [{targetGroupArn: "arn:aws:elasticloadbalancing:ap-south-1:123456789012:targetgroup/tg-\($svc)-a/1",
          advancedConfiguration: {alternateTargetGroupArn: "arn:aws:elasticloadbalancing:ap-south-1:123456789012:targetgroup/tg-\($svc)-b/2"}}],
        deploymentConfiguration: {strategy: $strategy, bakeTimeInMinutes: $bake,
          alarms: {alarmNames: ["cloudforge-staging-\($svc)-deployment-5xx"], enable: $alarm, rollback: $alarm}},
        currentServiceDeployment: (if $dep == "" then null else $dep end)}
        + (if $tags then {tags: [{key: "Project", value: "cloudforge"}, {key: "DesiredCount", value: $tag}]} else {} end)]}' ;;
  "cloudwatch describe-alarms")
    # alarm-state: StateValue of every alarm (default OK)
    names=(); collect=0
    for a in "${@:3}"; do
      case "$a" in
        --alarm-names) collect=1 ;;
        --*) collect=0 ;;
        *) if ((collect)); then names+=("$a"); fi ;;
      esac
    done
    printf '%s\n' "${names[@]}" | jq -R . | jq -s --arg state "$(cat "$S/alarm-state" 2>/dev/null || echo OK)" \
      '{MetricAlarms: map({AlarmName: ., StateValue: $state})}' ;;
  "ecs describe-service-deployments")
    # A deployment walks SCALE_UP → BAKE_TIME → SUCCESSFUL, one step per poll. ecs/<svc>/behaviour:
    #   complete (default) · rollback: ECS rolls back by itself · never: stuck before traffic moves
    #   · bake-forever: stays in BAKE_TIME · late-rollback: traffic moves, then the alarm rolls it back
    id=$(arg --service-deployment-arns "$@"); id="${id##*/}"; f="$S/deployments/$id"
    [[ -d "$f" ]] || { echo '{"serviceDeployments":[],"failures":[{"reason":"MISSING"}]}'; exit 0; }
    svc=$(cat "$f/service"); n=$(( $(cat "$f/polls") + 1 )); echo "$n" >"$f/polls"
    behaviour=$(cat "$f/behaviour"); stopped=$(cat "$f/stopped" 2>/dev/null || true)
    if [[ "$stopped" == ROLLBACK ]]; then status=ROLLBACK_SUCCESSFUL; stage=-
    else
      case "$behaviour:$n" in
        rollback:1 | never:* | complete:1 | bake-forever:1 | late-rollback:1) status=IN_PROGRESS; stage=SCALE_UP ;;
        late-rollback:2) status=IN_PROGRESS; stage=BAKE_TIME ;;
        late-rollback:*) status=ROLLBACK_SUCCESSFUL; stage=-; reason="alarm deployment-5xx is in ALARM" ;;
        rollback:*) status=ROLLBACK_SUCCESSFUL; stage=-; reason="alarm deployment-5xx is in ALARM" ;;
        bake-forever:*) status=IN_PROGRESS; stage=BAKE_TIME ;;
        complete:2) status=IN_PROGRESS; stage=BAKE_TIME ;;
        complete:*) status=SUCCESSFUL; stage=- ;;
      esac
    fi
    case "$status:$stage" in
      IN_PROGRESS:BAKE_TIME | SUCCESSFUL:*) cp "$f/target" "$S/ecs/$svc/current" ;;
      ROLLBACK_SUCCESSFUL:*) cp "$f/source" "$S/ecs/$svc/current" ;;
    esac
    # The revision it replaced: deployments/<id>/source (its task definition); no-source: ECS names
    # none. Like real ECS after the bake, the source's requestedTaskCount is 0 (blue scaled down).
    jq -n --arg s "$status" --arg st "$stage" --arg r "${reason:-}" --arg id "$id" --arg svc "$svc" \
      --argjson count 0 \
      --argjson src "$([[ -f "$f/no-source" ]] && echo false || echo true)" \
      '{failures: [], serviceDeployments: [{status: $s, statusReason: $r,
          sourceServiceRevisions: (if $src then [{arn: "arn:aws:ecs:ap-south-1:123456789012:service-revision/cloudforge-staging/\($svc)/src-\($id)", requestedTaskCount: $count}] else [] end)}
        + (if $st == "-" then {} else {lifecycleStage: $st} end)]}' ;;
  "ecs describe-service-revisions")
    rev=$(arg --service-revision-arns "$@"); id="${rev##*/src-}"
    echo "describe-service-revisions $id" >>"$S/revision-lookups"
    jq -n --arg td "$(cat "$S/deployments/$id/source")" '{failures: [], serviceRevisions: [{taskDefinition: $td}]}' ;;
  "ecs stop-service-deployment")
    id=$(arg --service-deployment-arn "$@"); echo "$(arg --stop-type "$@")" >"$S/deployments/${id##*/}/stopped"
    echo "stopped ${id##*/}" >>"$S/stops" ;;
  "ecs describe-task-definition")
    td=$(arg --task-definition "$@"); key="${td##*/}"; key="${key%%:*}"
    if [[ "$td" == *:* && "$td" == arn:* ]]; then f="$S/td/by-arn/$(basename "$td" | tr ':' '_')"; else f="$S/td/$key.json"; fi
    [[ -f "$f" ]] || { echo "An error occurred (ClientException) Unable to describe task definition." >&2; exit 254; }
    cat "$f" ;;
  "ecs register-task-definition")
    input=$(arg --cli-input-json "$@"); family=$(jq -r .family <<<"$input")
    n=$(( $(cat "$S/td/$family.rev" 2>/dev/null || echo 1) + 1 )); echo "$n" >"$S/td/$family.rev"
    arn="arn:aws:ecs:ap-south-1:123456789012:task-definition/$family:$n"
    jq -c . <<<"$input" >"$S/registered-$family.json"
    out=$(jq --arg arn "$arn" '{taskDefinition: (del(.tags) + {taskDefinitionArn: $arn})}' <<<"$input")
    mkdir -p "$S/td/by-arn"; echo "$out" >"$S/td/by-arn/${family}_$n"; echo "$out" ;;
  "ecs list-tasks")
    # One task per desired count, named <svc>-<i>.
    svc=$(arg --service-name "$@")
    jq -n --argjson n "$(cat "$S/ecs/$svc/desired" 2>/dev/null || echo 1)" --arg svc "$svc" \
      '[range($n) | "arn:aws:ecs:ap-south-1:123456789012:task/cloudforge-staging/\($svc)-\(.)"]' ;;
  "ecs describe-tasks")
    # The tasks run the service's current revision, with the digest its image names (ECS resolves a
    # tag to a digest the same way). ecs/<svc>/wrong-digest: the tasks report another digest.
    tasks=(); collect=0
    for a in "${@:3}"; do
      case "$a" in --tasks) collect=1 ;; --*) collect=0 ;; *) ((collect)) && tasks+=("$a") ;; esac
    done
    svc=$(basename "${tasks[0]}"); svc="${svc%-*}"; d="$S/ecs/$svc"; td=$(cat "$d/current")
    image=$(jq -r --arg c "$svc" '.taskDefinition.containerDefinitions[] | select(.name == $c) | .image' \
      "$S/td/by-arn/$(basename "$td" | tr ':' '_')")
    if [[ "$image" == *@* ]]; then digest="${image##*@}"; else digest="sha256:$(printf '%064d' 8)"; fi
    [[ -f "$d/wrong-digest" ]] && digest="sha256:$(printf '%064d' 9)"
    printf '%s\n' "${tasks[@]}" | jq -R . | jq -s --arg td "$td" --arg svc "$svc" --arg digest "$digest" \
      '{failures: [], tasks: [to_entries[] | {taskArn: .value, lastStatus: "RUNNING", taskDefinitionArn: $td,
        containers: [{name: $svc, imageDigest: $digest}, {name: "log-router", imageDigest: "sha256:x"}],
        attachments: [{details: [{name: "privateIPv4Address", value: "10.0.0.\(.key + 1)"}]}]}]}' ;;
  "elbv2 describe-target-health")
    # Prints what --query ...healthy...Target.Id --output text prints: the healthy task addresses.
    # Only target group "a" holds the tasks; ecs/<svc>/unhealthy: none of them is healthy.
    tg=$(arg --target-group-arn "$@"); name=$(cut -d/ -f2 <<<"$tg"); svc="${name#tg-}"; svc="${svc%-*}"
    if [[ "$name" == *-a && ! -f "$S/ecs/$svc/unhealthy" ]]; then
      n=$(cat "$S/ecs/$svc/desired" 2>/dev/null || echo 1)
      for ((i = 1; i <= n; i++)); do printf '10.0.0.%s\t' "$i"; done | sed 's/\t$//'; echo
    else
      echo
    fi ;;
  "ecs update-service")
    svc=$(arg --service "$@"); td=$(arg --task-definition "$@"); count=$(arg --desired-count "$@")
    if [[ -n "$count" ]]; then echo "$count" >"$S/ecs/$svc/desired"; echo "$svc $count" >>"$S/scales"; fi
    # drain-on-stop (N): scaling to 0 leaves one task stopping for N more describes.
    if [[ "$count" == 0 && -f "$S/ecs/$svc/drain-on-stop" ]]; then mv "$S/ecs/$svc/drain-on-stop" "$S/ecs/$svc/drain"; fi
    # Only the task count changed: no new deployment.
    if [[ -z "$td" ]]; then echo "$svc"; exit 0; fi
    echo "$svc $td" >>"$S/updates"
    n=$(( $(cat "$S/deployments/.count" 2>/dev/null || echo 0) + 1 )); echo "$n" >"$S/deployments/.count"
    f="$S/deployments/$n"; mkdir -p "$f"
    echo "$svc" >"$f/service"; echo "$td" >"$f/target"; cp "$S/ecs/$svc/current" "$f/source"; echo 0 >"$f/polls"
    # A redeploy (rollback of a finished deployment) always completes.
    if [[ -f "$S/ecs/$svc/deployment" ]]; then echo complete >"$f/behaviour"
    else cat "$S/ecs/$svc/behaviour" 2>/dev/null >"$f/behaviour" || echo complete >"$f/behaviour"; fi
    arn="arn:aws:ecs:ap-south-1:123456789012:service-deployment/cloudforge-staging/$svc/$n"
    cp "$S/ecs/$svc/deployment" "$S/ecs/$svc/deployment-before" 2>/dev/null || rm -f "$S/ecs/$svc/deployment-before"
    echo "$arn" >"$S/ecs/$svc/deployment"; touch "$S/ecs/$svc/lag"
    # The real response has service.currentServiceDeployment null; print only what --query asks for.
    case "$(arg --query "$@")" in
      service.serviceName) echo "$svc" ;;
      *) echo "None" ;;
    esac ;;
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
# Mock gh api <path>: answers with $MOCK_STATE/api/<path, every non-alphanumeric character as _>, or [].
if [[ "$1" == api ]]; then
  f="$S/api/$(tr -c 'a-zA-Z0-9\n' '_' <<<"$2")"
  if [[ -f "$f" ]]; then cat "$f"; else echo '[]'; fi
  exit 0
fi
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
cat >"$mockbin/curl" <<'MOCK'
#!/usr/bin/env bash
# Mock curl: a tiny CloudForge behind CloudFront, answering like nginx + the backend. $MOCK_STATE:
#   site/revision            commit both versions report (frontend-revision / backend-revision override)
#   site/no-version-json     /version.json is missing (nginx then serves the page, HTTP 200)
#   site/no-bundle           the page references no JavaScript bundle
#   site/user-email, site/user-password   the smoke-test user
#   http-page, http-api      HTTP status of / and of an anonymous /api/users/me
set -euo pipefail
S="$MOCK_STATE"; W="$S/site"
printf '%s\n' "$*" >>"$S/curl-args"
out=/dev/null method=GET header="" data="" url=""
while (($#)); do
  case "$1" in
    -o) out="$2"; shift ;;
    -w | --max-time) shift ;;
    -X) method="$2"; shift ;;
    -H) if [[ "$2" == @- ]]; then header=$(cat); fi; shift ;;
    --data-binary) if [[ "$2" == @- ]]; then data=$(cat); fi; shift ;;
    -*) ;;
    *) url="$1" ;;
  esac
  shift
done
echo "curl $method $url" >>"$S/calls"
path="/${url#*://*/}"; [[ "$url" == *://*/* ]] || path=/
reply() { printf '%s' "$3" >"$out"; printf '%s %s' "$1" "$2"; }
rev() { cat "$W/$1-revision" 2>/dev/null || cat "$W/revision" 2>/dev/null || echo unknown; }
page='<html><div id="root"></div></html>'
[[ -f "$W/no-bundle" ]] || page='<html><script type="module" crossorigin src="/assets/index-Ab12_c.js"></script></html>'
case "$method $path" in
  "GET /") reply "$(cat "$S/http-page" 2>/dev/null || echo 200)" "text/html" "$page" ;;
  "GET /assets/index-Ab12_c.js") reply 200 "application/javascript" "console.log(1)" ;;
  "GET /version.json")
    if [[ -f "$W/no-version-json" ]]; then reply 200 "text/html" "$page"
    else reply 200 "application/json" "{\"revision\":\"$(rev frontend)\"}"; fi ;;
  "GET /api/version") reply 200 "application/json" "{\"revision\":\"$(rev backend)\"}" ;;
  "POST /api/auth/login")
    if [[ -f "$W/user-email" ]] && jq -e --arg e "$(cat "$W/user-email")" --arg p "$(cat "$W/user-password")" \
        '.email == $e and .password == $p' >/dev/null 2>&1 <<<"$data"; then
      reply 200 "application/json" '{"accessToken":"tok-123","tokenType":"Bearer","expiresIn":600}'
    else reply 401 "application/problem+json" '{"code":"BAD_CREDENTIALS"}'; fi ;;
  "GET /api/users/me")
    if [[ "$header" == "Authorization: Bearer tok-123" ]]; then
      reply 200 "application/json" "{\"email\":\"$(cat "$W/user-email")\"}"
    else reply "$(cat "$S/http-api" 2>/dev/null || echo 401)" "application/problem+json" '{"code":"AUTHENTICATION_REQUIRED"}'; fi ;;
  *) reply 200 "text/html" "$page" ;; # nginx: unknown paths get the page
esac
MOCK
chmod +x "$mockbin"/*

# ---- harness --------------------------------------------------------------------------------------
# new_state: a fresh mock world in $MOCK_STATE.
new_state() {
  export MOCK_STATE="$work/state-$((passed + failed))"
  rm -rf "$MOCK_STATE"
  mkdir -p "$MOCK_STATE"/{ecr/cloudforge-backend,ecr/cloudforge-frontend,manifests,attested,td,images,deployments}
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
receipt "promotion: staging records a successful release" 0 record
expect_file "$MOCK_STATE/receipt-$SHA" "$D_BACKEND $D_FRONTEND signed-in"
done_test
receipt "promotion: staging can retry the same release" 0 record; done_test
receipt "promotion: production accepts the staged pair" 0 check; done_test
receipt "promotion: production rejects a different pair" nonzero check "$D_BACKEND"; done_test
receipt "promotion: staging cannot overwrite an existing receipt" nonzero record "$D_BACKEND"; done_test

# A receipt from before the signed-in check (no marker) no longer qualifies a release.
new_state
echo "$D_BACKEND $D_FRONTEND" >"$MOCK_STATE/receipt-$SHA"
receipt "promotion: a receipt without the signed-in check is refused" nonzero check
expect_output "predates the signed-in release check"
done_test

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

# ---- ecs-deploy.sh (blue/green) -------------------------------------------------------------------
# ecs_world [backend-image-tag]: two blue/green services on revision 1, task definitions with tags.
ecs_world() {
  local running="${1:-$OLD_SHA}" c
  for c in backend frontend; do
    mkdir -p "$MOCK_STATE/ecs/$c" "$MOCK_STATE/td/by-arn"
    echo "arn:aws:ecs:ap-south-1:123456789012:task-definition/cloudforge-staging-$c:1" >"$MOCK_STATE/ecs/$c/current"
    jq -n --arg c "$c" --arg image "123456789012.dkr.ecr.ap-south-1.amazonaws.com/cloudforge-$c:$running" '{
      taskDefinition: {taskDefinitionArn: "arn:aws:ecs:ap-south-1:123456789012:task-definition/cloudforge-staging-\($c):1",
        family: "cloudforge-staging-\($c)", revision: 1, status: "ACTIVE", cpu: "256", memory: "512",
        containerDefinitions: [{name: $c, image: $image, essential: true}, {name: "log-router", image: "fluent-bit:3"}]},
      tags: [{key: "Project", value: "cloudforge"}, {key: "aws:cloudformation:stack-name", value: "x"}]}' \
      >"$MOCK_STATE/td/cloudforge-staging-$c.json"
    cp "$MOCK_STATE/td/cloudforge-staging-$c.json" "$MOCK_STATE/td/by-arn/cloudforge-staging-${c}_1"
  done
  site_runs "$SHA"
}
TD1="arn:aws:ecs:ap-south-1:123456789012:task-definition/cloudforge-staging"
# site_runs <commit>: what the public site reports (the deployed commit, once traffic moved)
site_runs() { mkdir -p "$MOCK_STATE/site"; echo "$1" >"$MOCK_STATE/site/revision"; }
# A short default rollout timeout makes a wait that never ends fail in seconds instead of
# 15 minutes. Scenarios can still override it (later env assignments win).
deploy() {
  local name="$1" expect="$2"
  shift 2
  run "$name" "$expect" env BACKEND_IMAGE_DIGEST="$D_BACKEND" FRONTEND_IMAGE_DIGEST="$D_FRONTEND" \
    APP_URL=https://app.example DEPLOY_URL_RETRY_DELAY=0 DEPLOY_ROLLOUT_TIMEOUT=30 "$@" \
    "$scripts/ecs-deploy.sh" staging "$SHA"
}
expect_current() { expect_file "$MOCK_STATE/ecs/$1/current" "$2"; }

new_state; ecs_world
deploy "deploy: both services switch traffic by digest, public check, bake time" 0
expect_file "$MOCK_STATE/registered-cloudforge-staging-backend.json" "cloudforge-backend@$D_BACKEND"
expect_file "$MOCK_STATE/registered-cloudforge-staging-backend.json" '"key":"Project"'
[[ -z "$current" ]] || ! grep -q 'aws:cloudformation' "$MOCK_STATE/registered-cloudforge-staging-backend.json" || fail_test "aws:* tags must be dropped"
[[ -z "$current" ]] || jq -e '.containerDefinitions[] | select(.name == "log-router") | .image == "fluent-bit:3"' \
  "$MOCK_STATE/registered-cloudforge-staging-backend.json" >/dev/null || fail_test "other containers must be unchanged"
expect_current backend "$TD1-backend:2"
expect_current frontend "$TD1-frontend:2"
expect_file "$MOCK_STATE/calls" "curl GET https://app.example/api/version"
expect_file "$MOCK_STATE/calls" "curl GET https://app.example/version.json"
expect_file "$MOCK_STATE/calls" "curl GET https://app.example/assets/index-Ab12_c.js"
expect_file "$GITHUB_STEP_SUMMARY" "both versions = \`$SHA\`"
expect_file "$GITHUB_STEP_SUMMARY" "no smoke-test user"
expect_file "$GITHUB_STEP_SUMMARY" "every task runs the verified digest and is a healthy load balancer target"
expect_file "$GITHUB_STEP_SUMMARY" "✅ live, bake time passed"
expect_no_call "stop-service-deployment"
# The public check runs while BOTH are baking: after the frontend switched, before any finished.
# The public check runs while BOTH are baking: after the frontend's traffic switch, before the
# script waits for the backend's bake time to end.
[[ -z "$current" ]] || awk '/service-deployments.*frontend/ && !f {f=NR} /^curl/ && !c {c=NR}
    /service-deployments.*backend/ {b=NR} END {exit !(f && c > f && b > c)}' \
  "$MOCK_STATE/calls" || fail_test "public check must run between the frontend switch and the end of bake time"
done_test

new_state; ecs_world
echo rollback >"$MOCK_STATE/ecs/frontend/behaviour"
echo bake-forever >"$MOCK_STATE/ecs/backend/behaviour"
deploy "deploy: ECS rolls frontend back; backend (baking) is rolled back at once" nonzero
expect_output "frontend rolled back by ECS"
expect_file "$MOCK_STATE/stops" "stopped 1"
expect_current backend "$TD1-backend:1"
expect_current frontend "$TD1-frontend:1"
expect_output "Database not rolled back"
expect_no_call "curl"
done_test

new_state; ecs_world
echo bake-forever >"$MOCK_STATE/ecs/backend/behaviour"
echo bake-forever >"$MOCK_STATE/ecs/frontend/behaviour"
echo 503 >"$MOCK_STATE/http-page"
deploy "deploy: a failed public check during bake time moves both back to blue" nonzero
expect_output "Release check failed"
expect_file "$MOCK_STATE/stops" "stopped 2"
expect_file "$MOCK_STATE/stops" "stopped 1"
expect_current backend "$TD1-backend:1"
expect_current frontend "$TD1-frontend:1"
expect_output "↩️ backend is back on"
done_test

new_state; ecs_world
echo 503 >"$MOCK_STATE/http-api"
# Here both deployments have already finished (bake time over, blue gone) when the rollback looks at
# them, so stopping is impossible: each is deployed again with its previous revision.
deploy "deploy: a finished deployment is redeployed with its previous revision" nonzero
expect_output "Release check failed"
expect_no_call "stop-service-deployment"
expect_file "$MOCK_STATE/updates" "frontend $TD1-frontend:1"
expect_file "$MOCK_STATE/updates" "backend $TD1-backend:1"
expect_current backend "$TD1-backend:1"
expect_current frontend "$TD1-frontend:1"
# The recovery deployments are followed to the end (SUCCESSFUL), then the running revision checked.
expect_output "↩️ backend is back on $TD1-backend:1"
expect_output "↩️ frontend is back on $TD1-frontend:1"
expect_file "$GITHUB_STEP_SUMMARY" "↩️ rolled back"
done_test

# --- release checks: prove which build answered, and that it works ---
new_state; ecs_world
echo bake-forever >"$MOCK_STATE/ecs/backend/behaviour"
echo bake-forever >"$MOCK_STATE/ecs/frontend/behaviour"
echo "$OLD_SHA" >"$MOCK_STATE/site/backend-revision"
deploy "release check: the old backend answering (HTTP 200) is a failure, not a pass" nonzero
expect_output "backend version: 200"
expect_output "expected revision $SHA"
expect_file "$MOCK_STATE/stops" "stopped 1"
expect_file "$MOCK_STATE/stops" "stopped 2"
done_test

new_state; ecs_world
echo bake-forever >"$MOCK_STATE/ecs/backend/behaviour"
echo bake-forever >"$MOCK_STATE/ecs/frontend/behaviour"
touch "$MOCK_STATE/site/no-version-json"
deploy "release check: a missing version.json (nginx answers with the page, 200) fails" nonzero
expect_output "frontend version: 200 text/html"
done_test

new_state; ecs_world
echo bake-forever >"$MOCK_STATE/ecs/frontend/behaviour"
touch "$MOCK_STATE/site/no-bundle"
deploy "release check: a page without its JavaScript bundle fails" nonzero
expect_output "no /assets/*.js bundle referenced"
done_test

new_state; ecs_world
echo smoke@example.com >"$MOCK_STATE/site/user-email"; echo 'S3cret-pw!' >"$MOCK_STATE/site/user-password"
deploy "release check: the smoke-test user signs in and reads its own profile" 0 \
  SMOKE_TEST_EMAIL=smoke@example.com SMOKE_TEST_PASSWORD='S3cret-pw!'
expect_file "$MOCK_STATE/calls" "curl POST https://app.example/api/auth/login"
expect_file "$GITHUB_STEP_SUMMARY" "test user signed in"
expect_output "::add-mask::tok-123"
# Neither the password nor the session token may reach a command line or the log.
[[ -z "$current" ]] || ! grep -qF 'S3cret-pw!' "$MOCK_STATE/curl-args" || fail_test "password on a curl command line"
[[ -z "$current" ]] || ! grep -qF 'tok-123' "$MOCK_STATE/curl-args" || fail_test "token on a curl command line"
[[ -z "$current" ]] || ! grep -qF 'S3cret-pw!' <<<"$output" || fail_test "password in the log"
[[ -z "$current" ]] || ! grep -v '::add-mask::' <<<"$output" | grep -qF 'tok-123' || fail_test "token in the log"
expect_file "$GITHUB_OUTPUT" "signed_in=true"
done_test

new_state; ecs_world
# shellcheck disable=SC2016 # the command text is expanded later, inside the deploy script
deploy "end-to-end: the journeys run during the bake with this commit and the public URL" 0 \
  AWS_SESSION_TOKEN=secret-session E2E_SUITE=full \
  E2E_COMMAND='[[ "$EXPECTED_REVISION" == '"$SHA"' && "$APP_URL" == https://app.example && -z "${AWS_SESSION_TOKEN:-}" ]] && echo journeys-ran'
expect_output "journeys-ran"
expect_file "$GITHUB_STEP_SUMMARY" "journeys passed"
# Only a staging release that passed the full journeys qualifies for production (deploy.yml).
expect_file "$GITHUB_OUTPUT" "e2e_suite=full"
[[ -z "$current" ]] || ! grep -qF "the full journeys did not run" "$GITHUB_STEP_SUMMARY" || fail_test "a full pass must not warn"
done_test

new_state; ecs_world
deploy "end-to-end: staging with only the read-only journeys does not qualify for production" 0 \
  E2E_SUITE=limited E2E_COMMAND=true
expect_file "$GITHUB_OUTPUT" "e2e_suite=limited"
[[ -z "$current" ]] || ! grep -qF "e2e_suite=full" "$GITHUB_OUTPUT" || fail_test "limited reported as full"
expect_file "$GITHUB_STEP_SUMMARY" "the full journeys did not run (E2E_SUITE=limited): this release cannot be promoted"
done_test

new_state; ecs_world
deploy "end-to-end: staging without journeys does not qualify for production" 0
[[ -z "$current" ]] || ! grep -qF "e2e_suite=" "$GITHUB_OUTPUT" || fail_test "no journeys, but an e2e_suite output"
expect_file "$GITHUB_STEP_SUMMARY" "the full journeys did not run (E2E_SUITE=none): this release cannot be promoted"
done_test

new_state; ecs_world
deploy "end-to-end: a failing journey moves both services back" nonzero E2E_SUITE=full E2E_COMMAND='exit 3'
expect_output "End-to-end tests failed"
expect_output "↩️ backend is back on $TD1-backend:1"
expect_output "↩️ frontend is back on $TD1-frontend:1"
done_test

new_state; ecs_world
deploy "end-to-end: journeys that hang are stopped and rolled back" nonzero E2E_SUITE=full E2E_COMMAND='sleep 30' \
  DEPLOY_E2E_TIMEOUT=1
expect_output "End-to-end tests timed out"
expect_output "↩️ backend is back on $TD1-backend:1"
done_test

new_state; ecs_world
deploy "release check: without a smoke-test user the release does not qualify for production" 0
expect_output "release check 1: passed"
expect_file "$GITHUB_STEP_SUMMARY" "cannot be promoted"
[[ -z "$current" ]] || ! grep -q "signed_in" "$GITHUB_OUTPUT" || fail_test "signed_in must not be set"
done_test

new_state; ecs_world
echo bake-forever >"$MOCK_STATE/ecs/backend/behaviour"
echo bake-forever >"$MOCK_STATE/ecs/frontend/behaviour"
echo smoke@example.com >"$MOCK_STATE/site/user-email"; echo 'right' >"$MOCK_STATE/site/user-password"
deploy "release check: a smoke-test login that fails moves both back to blue" nonzero \
  SMOKE_TEST_EMAIL=smoke@example.com SMOKE_TEST_PASSWORD=wrong
expect_output "smoke-test login: HTTP 401"
expect_file "$MOCK_STATE/stops" "stopped 1"
done_test

new_state; ecs_world
run "deploy: production without the smoke-test user is refused" nonzero env BACKEND_IMAGE_DIGEST="$D_BACKEND" \
  FRONTEND_IMAGE_DIGEST="$D_FRONTEND" APP_URL=https://app.example E2E_SUITE=limited E2E_COMMAND=true \
  "$scripts/ecs-deploy.sh" production "$SHA"
expect_output "Production needs the smoke-test user"
expect_no_call "aws sts"
done_test

# Production: exactly the read-only journeys. The full suite writes requests with the E2E accounts.
prod_e2e() {
  local name="$1"
  shift
  run "$name" nonzero env BACKEND_IMAGE_DIGEST="$D_BACKEND" FRONTEND_IMAGE_DIGEST="$D_FRONTEND" \
    APP_URL=https://app.example SMOKE_TEST_EMAIL=smoke@example.com SMOKE_TEST_PASSWORD=x "$@" \
    "$scripts/ecs-deploy.sh" production "$SHA"
}
new_state; ecs_world
prod_e2e "end-to-end: production refuses the full (writing) suite before any change" E2E_SUITE=full E2E_COMMAND=true
expect_output "Production runs exactly the read-only end-to-end journeys"
expect_no_call "aws sts"
done_test

new_state; ecs_world
prod_e2e "end-to-end: production without the read-only journeys is refused"
expect_output "Production runs exactly the read-only end-to-end journeys"
expect_no_call "aws sts"
done_test

new_state; ecs_world
deploy "end-to-end: an unknown suite name is refused" nonzero E2E_SUITE=everything E2E_COMMAND=true
expect_output "E2E_SUITE must be full, limited or empty"
expect_no_call "aws sts"
done_test

new_state; ecs_world
deploy "end-to-end: journeys without a suite name are refused" nonzero E2E_COMMAND=true
expect_output "E2E_COMMAND is set but E2E_SUITE is not"
expect_no_call "aws sts"
done_test

new_state; ecs_world
echo never >"$MOCK_STATE/ecs/backend/behaviour"
deploy "deploy: traffic that never moves times out and is rolled back" nonzero DEPLOY_ROLLOUT_TIMEOUT=1
expect_output "backend deployment timed out"
expect_file "$MOCK_STATE/stops" "stopped 1"
expect_no_call "--service frontend"
done_test

new_state; ecs_world
echo ROLLING >"$MOCK_STATE/ecs/backend/strategy"
deploy "deploy: a service that is not blue/green is refused before any change" nonzero
expect_output "does not use the BLUE_GREEN strategy"
expect_no_call "register-task-definition"
done_test

new_state; ecs_world
deploy "deploy: staging without APP_URL is refused" nonzero APP_URL=
expect_output "APP_URL must be set"
expect_no_call "aws sts"
done_test

new_state; ecs_world
run "deploy: production without APP_URL is refused too" nonzero env BACKEND_IMAGE_DIGEST="$D_BACKEND" \
  FRONTEND_IMAGE_DIGEST="$D_FRONTEND" APP_URL= SMOKE_TEST_EMAIL=smoke@example.com SMOKE_TEST_PASSWORD=x \
  E2E_SUITE=limited E2E_COMMAND=true "$scripts/ecs-deploy.sh" production "$SHA"
expect_output "APP_URL must be set"
expect_no_call "aws sts"
done_test

new_state; ecs_world
echo ALARM >"$MOCK_STATE/alarm-state"
deploy "preflight: a deployment alarm already firing blocks the release (ECS would ignore it)" nonzero
expect_output "Deployment alarm already firing"
expect_no_call "register-task-definition"
expect_no_call "update-service"
done_test

new_state; ecs_world
echo ALARM >"$MOCK_STATE/alarm-state"
deploy "preflight: ignore_active_alarms lets a manual fix through, with a warning" 0 DEPLOY_IGNORE_ACTIVE_ALARMS=true
expect_output "Alarm protection off"
expect_current backend "$TD1-backend:2"
done_test

new_state; ecs_world
touch "$MOCK_STATE/ecs/frontend/alarms-off"
deploy "preflight: a service without a rollback alarm is refused before any change" nonzero
expect_output "No rollback alarm"
expect_no_call "register-task-definition"
done_test

new_state; ecs_world
echo 40 >"$MOCK_STATE/ecs/backend/bake"
deploy "preflight: a bake time that cannot finish within the credentials is refused" nonzero
expect_output "Bake time too long"
expect_no_call "register-task-definition"
done_test

# Simulate cancellation after the backend switched. A retry must finish the frontend.
new_state; ecs_world
active="$MOCK_STATE/td/by-arn/cloudforge-staging-backend_1"
jq --arg d "$D_BACKEND" '.taskDefinition.containerDefinitions[0].image |= (split(":")[0] + "@" + $d)' \
  "$active" >"$MOCK_STATE/backend-active"
mv "$MOCK_STATE/backend-active" "$active"
in_ecr cloudforge-backend "$SHA" "$D_BACKEND"
deploy "retry: resume after a backend-only rollout" 0 DEPLOY_MODE=automatic
expect_no_call "update-service --cluster cloudforge-staging --service backend"
expect_file "$MOCK_STATE/updates" "frontend arn"
done_test

# Cancelled while the backend was baking; the retry finds the image live with its deployment still
# running. The alarm then rolls it back: the retry must fail (no receipt), not report success.
new_state; ecs_world
active="$MOCK_STATE/td/by-arn/cloudforge-staging-backend_1"
jq --arg d "$D_BACKEND" '.taskDefinition.containerDefinitions[0].image |= (split(":")[0] + "@" + $d)' \
  "$active" >"$MOCK_STATE/backend-active"
mv "$MOCK_STATE/backend-active" "$active"
in_ecr cloudforge-backend "$SHA" "$D_BACKEND"
earlier="$MOCK_STATE/deployments/7"
mkdir -p "$earlier"
echo backend >"$earlier/service"; echo "$TD1-backend:1" >"$earlier/target"; echo "$TD1-backend:0" >"$earlier/source"
echo 0 >"$earlier/polls"; echo late-rollback >"$earlier/behaviour"
echo "arn:aws:ecs:ap-south-1:123456789012:service-deployment/cloudforge-staging/backend/7" >"$MOCK_STATE/ecs/backend/deployment"
deploy "retry: a deployment an earlier attempt started is followed to the end; a late rollback fails the run" \
  nonzero DEPLOY_MODE=automatic
expect_output "backend rolled back by ECS"
expect_no_call "update-service --cluster cloudforge-staging --service backend"
expect_output "↩️ frontend is back on $TD1-frontend:1"
[[ -z "$current" ]] || ! grep -q '| backend |.*✅ live' "$GITHUB_STEP_SUMMARY" || fail_test "backend must not be reported live"
done_test

# earlier_backend_attempt <behaviour> [image tag of :0]: an earlier attempt (cancelled) registered the backend image and
# started deployment 7 from revision :0; this run finds the image live and follows that deployment.
earlier_backend_attempt() {
  local active="$MOCK_STATE/td/by-arn/cloudforge-staging-backend_1" earlier="$MOCK_STATE/deployments/7"
  jq --arg d "$D_BACKEND" '.taskDefinition.containerDefinitions[0].image |= (split(":")[0] + "@" + $d)' \
    "$active" >"$MOCK_STATE/backend-active"
  # Revision :0, the one that attempt replaced, still runs the old image (or Terraform's placeholder).
  jq --arg image "123456789012.dkr.ecr.ap-south-1.amazonaws.com/cloudforge-backend:${2:-$OLD_SHA}" \
    '.taskDefinition.taskDefinitionArn |= sub(":1$"; ":0") | .taskDefinition.containerDefinitions[0].image = $image' \
    "$MOCK_STATE/td/cloudforge-staging-backend.json" >"$MOCK_STATE/td/by-arn/cloudforge-staging-backend_0"
  mv "$MOCK_STATE/backend-active" "$active"
  in_ecr cloudforge-backend "$SHA" "$D_BACKEND"
  mkdir -p "$earlier"
  echo backend >"$earlier/service"; echo "$TD1-backend:1" >"$earlier/target"; echo "$TD1-backend:0" >"$earlier/source"
  echo 0 >"$earlier/polls"; echo "$1" >"$earlier/behaviour"
  echo "arn:aws:ecs:ap-south-1:123456789012:service-deployment/cloudforge-staging/backend/7" >"$MOCK_STATE/ecs/backend/deployment"
}

new_state; ecs_world; earlier_backend_attempt complete
deploy "retry: rolling back an earlier attempt's finished deployment uses the revision ECS names" nonzero \
  DEPLOY_MODE=automatic E2E_SUITE=full E2E_COMMAND='exit 3'
expect_output "an earlier attempt replaced cloudforge-staging-backend:0, according to ECS"
expect_no_call "--service backend --desired-count 0"
expect_file "$MOCK_STATE/updates" "backend $TD1-backend:0"
expect_output "↩️ backend is back on $TD1-backend:0"
expect_output "↩️ frontend is back on $TD1-frontend:1"
done_test

# Production runs are manual: a re-run after a cancelled attempt must follow that attempt's deployment
# (still baking), not start a second one whose "previous revision" would already be the new version.
new_state; ecs_world; earlier_backend_attempt complete
deploy "retry (manual): an interrupted attempt of this release that is still deploying is followed" 0
expect_output "already switched by an earlier attempt"
expect_no_call "update-service --cluster cloudforge-staging --service backend"
expect_current backend "$TD1-backend:1"
done_test

new_state; ecs_world
mkdir -p "$MOCK_STATE/deployments/7"
echo backend >"$MOCK_STATE/deployments/7/service"; echo "$TD1-backend:1" >"$MOCK_STATE/deployments/7/target"
echo "$TD1-backend:0" >"$MOCK_STATE/deployments/7/source"; echo 0 >"$MOCK_STATE/deployments/7/polls"
echo bake-forever >"$MOCK_STATE/deployments/7/behaviour"
echo "arn:aws:ecs:ap-south-1:123456789012:service-deployment/cloudforge-staging/backend/7" >"$MOCK_STATE/ecs/backend/deployment"
deploy "preflight: a deployment of another version still running is refused before any change" nonzero
expect_output "Deployment still running"
expect_no_call "register-task-definition"
expect_no_call "update-service"
done_test

new_state; ecs_world; touch "$MOCK_STATE/ecs/frontend/wrong-digest"
deploy "confirm: tasks that report another image digest than the verified one fail the release" nonzero \
  DEPLOY_ROLLOUT_TIMEOUT=3
expect_output "frontend tasks not confirmed::tasks not on the verified release"
expect_output "↩️ frontend is back on $TD1-frontend:1"
done_test

new_state; ecs_world; touch "$MOCK_STATE/ecs/backend/unhealthy"
deploy "confirm: a task that is not a healthy load balancer target fails the release" nonzero DEPLOY_ROLLOUT_TIMEOUT=3
expect_output "10.0.0.1 is not a healthy target"
done_test

new_state; ecs_world
deploy "confirm: every task runs the verified digest and is a healthy target" 0
expect_output "✅ backend: 1 tasks run the verified digest and are healthy targets"
expect_file "$GITHUB_STEP_SUMMARY" "every task runs the verified digest and is a healthy load balancer target"
done_test

# Ownership: this commit was released earlier and its deployment finished long ago. A re-run whose
# check fails must not roll back that release: this run did not make it.
new_state; ecs_world; earlier_backend_attempt complete; echo 5 >"$MOCK_STATE/deployments/7/polls"
deploy "retry: a finished deployment of an earlier release is not owned, so never rolled back" nonzero \
  DEPLOY_MODE=automatic E2E_SUITE=full E2E_COMMAND='exit 3'
expect_file "$GITHUB_STEP_SUMMARY" "| backend | \`$SHA\` | \`$D_BACKEND\` | already live |"
expect_no_call "update-service --cluster cloudforge-staging --service backend"
expect_no_call "describe-service-revisions"
expect_output "↩️ frontend is back on $TD1-frontend:1"
done_test

new_state; ecs_world; earlier_backend_attempt complete; touch "$MOCK_STATE/deployments/7/no-source"
deploy "retry: when ECS names no previous revision, the rollback says so instead of guessing" nonzero \
  DEPLOY_MODE=automatic E2E_SUITE=full E2E_COMMAND='exit 3'
expect_output "Previous revision unknown"
expect_output "ECS did not name the revision it replaced"
expect_no_call "update-service --cluster cloudforge-staging --service backend"
expect_output "↩️ frontend is back on $TD1-frontend:1"
done_test

new_state; ecs_world; earlier_backend_attempt complete not-deployed-by-terraform
deploy "retry: an earlier attempt's failed first release (source: Terraform's placeholder) goes back to 0 tasks" nonzero \
  DEPLOY_MODE=automatic E2E_SUITE=full E2E_COMMAND='exit 3'
expect_output "↩️ backend is back to 0 tasks"
expect_file "$MOCK_STATE/scales" "backend 0"
expect_no_call "update-service --cluster cloudforge-staging --service backend --task-definition"
done_test

# A new environment: Terraform created the services with 0 tasks, a placeholder image and the
# DesiredCount tag. The first release starts the tasks.
first_release_world() {
  ecs_world not-deployed-by-terraform
  local c
  for c in backend frontend; do echo 0 >"$MOCK_STATE/ecs/$c/desired"; echo 2 >"$MOCK_STATE/ecs/$c/tag"; done
}
new_state; first_release_world
deploy "first release: a new environment goes from 0 tasks to its DesiredCount tag" 0 DEPLOY_MODE=automatic
expect_output "First release of backend"
expect_file "$MOCK_STATE/scales" "backend 2"
expect_file "$MOCK_STATE/scales" "frontend 2"
expect_file "$MOCK_STATE/ecs/backend/desired" "2"
expect_current frontend "$TD1-frontend:2"
done_test

new_state; first_release_world
echo rollback >"$MOCK_STATE/ecs/frontend/behaviour"
deploy "first release: a failed one goes back to 0 tasks, never redeploys the placeholder" nonzero
expect_output "↩️ frontend is back to 0 tasks"
expect_output "↩️ backend is back to 0 tasks"
expect_file "$MOCK_STATE/ecs/backend/desired" "0"
expect_file "$MOCK_STATE/ecs/frontend/desired" "0"
expect_no_call "update-service --cluster cloudforge-staging --service backend --task-definition $TD1-backend:1"
done_test

new_state; first_release_world
echo rollback >"$MOCK_STATE/ecs/frontend/behaviour"; echo 2 >"$MOCK_STATE/ecs/backend/drain-on-stop"
deploy "first release: the rollback waits until the tasks have really stopped" nonzero
expect_output "backend: stopping the first release (1 running, 0 pending)"
expect_output "↩️ backend is back to 0 tasks"
done_test

new_state; first_release_world
echo rollback >"$MOCK_STATE/ecs/frontend/behaviour"; touch "$MOCK_STATE/ecs/backend/stuck"
deploy "first release: tasks that never stop make the rollback incomplete, not done" nonzero DEPLOY_ROLLOUT_TIMEOUT=2
expect_output "Rollback of backend incomplete"
expect_output "tasks were still running or pending"
expect_output "↩️ frontend is back to 0 tasks"
done_test

new_state; ecs_world; echo 2 >"$MOCK_STATE/ecs/backend/tag"
deploy "deploy: a changed DesiredCount tag changes the task count with the release" 0
expect_output "Task count of backend: 1 → 2"
expect_file "$MOCK_STATE/scales" "backend 2"
expect_no_call "--service frontend --task-definition $TD1-frontend:2 --desired-count"
done_test

new_state; ecs_world; touch "$MOCK_STATE/ecs/frontend/no-tag"
deploy "preflight: a service without the DesiredCount tag is refused before any change" nonzero
expect_output "No task count"
expect_no_call "register-task-definition"
expect_no_call "update-service"
done_test

new_state; ecs_world; echo 0 >"$MOCK_STATE/ecs/backend/desired"
active="$MOCK_STATE/td/by-arn/cloudforge-staging-backend_1"
jq --arg d "$D_BACKEND" '.taskDefinition.containerDefinitions[0].image |= (split(":")[0] + "@" + $d)' \
  "$active" >"$MOCK_STATE/backend-active"
mv "$MOCK_STATE/backend-active" "$active"
in_ecr cloudforge-backend "$SHA" "$D_BACKEND"
deploy "retry: the image of a stopped first release with 0 tasks is not taken as live" 0 DEPLOY_MODE=automatic
expect_file "$MOCK_STATE/updates" "backend arn"
expect_file "$MOCK_STATE/scales" "backend 1"
done_test

new_state; ecs_world; rm -rf "$MOCK_STATE/ecs/frontend"
deploy "preflight: a missing service is refused before the backend changes" nonzero
expect_output "ECS service not found"
expect_no_call "register-task-definition"
expect_no_call "update-service"
done_test

# update-service succeeded but ECS never recorded a deployment for it: the service has changed, so
# the run must still try to put the previous revision back (not report "nothing" to roll back).
new_state; ecs_world; touch "$MOCK_STATE/ecs/backend/never-recorded"
deploy "start: a deployment ECS never records fails the run and redeploys the previous revision" nonzero
expect_output "No deployment started"
expect_file "$MOCK_STATE/updates" "backend $TD1-backend:1"
expect_output "Rollback of backend incomplete"
expect_no_call "update-service --cluster cloudforge-staging --service frontend"
done_test

new_state; ecs_world
jq '.taskDefinition.containerDefinitions[0].name = "api"' "$MOCK_STATE/td/cloudforge-staging-backend.json" >"$MOCK_STATE/x" \
  && mv "$MOCK_STATE/x" "$MOCK_STATE/td/cloudforge-staging-backend.json"
deploy "deploy: a task definition without the expected container fails" nonzero
expect_output "exactly one container named backend, found 0"
expect_no_call "register-task-definition"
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
    APP_URL=https://app.example DEPLOY_URL_RETRY_DELAY=0 "$scripts/ecs-deploy.sh" staging "$first"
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

# ---- release-summary.sh ---------------------------------------------------------------------------
# A throwaway repository: main has c1 -> c2 -> c3, and c-side is on another branch only.
history="$work/history"
git init -q "$history"
hgit() { git -C "$history" -c user.name=CI -c user.email=ci@example.org -c commit.gpgsign=false "$@"; }
hgit commit -q --allow-empty -m "change 1 | <b>"; c1=$(hgit rev-parse HEAD)
hgit commit -q --allow-empty -m "change 2 | <b>"; c2=$(hgit rev-parse HEAD)
hgit commit -q --allow-empty -m "change 3 | <b>"; c3=$(hgit rev-parse HEAD)
hgit update-ref refs/remotes/origin/main "$c3"
hgit checkout -q -b side "$c1"; hgit commit -q --allow-empty -m "side"; c_side=$(hgit rev-parse HEAD)
api() { mkdir -p "$MOCK_STATE/api"; cat >"$MOCK_STATE/api/$(tr -c 'a-zA-Z0-9\n' '_' <<<"$1")"; }
# deployed <environment> <sha> <id> <state>: one deployment with its newest status.
deployed() {
  local all="$MOCK_STATE/api/all-$1"
  mkdir -p "$MOCK_STATE/api"
  jq -n --arg sha "$2" --argjson id "$3" '{id: $id, sha: $sha}' >>"$all"
  jq -s . "$all" | api "repos/DevOps94-lk/cloudforge-platform/deployments?environment=$1&per_page=30"
  jq -s --arg sha "$2" 'map(select(.sha == $sha))' "$all" \
    | api "repos/DevOps94-lk/cloudforge-platform/deployments?environment=$1&sha=$2&per_page=30"
  jq -n --arg s "$4" --arg u "https://github.com/run/$3" '[{state: $s, log_url: $u}]' \
    | api "repos/DevOps94-lk/cloudforge-platform/deployments/$3/statuses?per_page=1"
}
summary_of() { run "$1" "$2" bash -c "cd '$history' && bash '$scripts/release-summary.sh' '$3'"; }

new_state; deployed staging "$c3" 31 success
summary_of "release summary: first production release of a staged commit" 0 "$c3"
expect_file "$GITHUB_STEP_SUMMARY" "first production release"
expect_file "$GITHUB_STEP_SUMMARY" "https://github.com/run/31"
[[ -z "$current" ]] || ! grep -q '<b>' "$GITHUB_STEP_SUMMARY" || fail_test "commit text must not inject markup"
done_test

new_state; deployed staging "$c3" 31 success; deployed production "$c2" 21 success
summary_of "release summary: moving production forward lists the new commits" 0 "$c3"
expect_file "$GITHUB_STEP_SUMMARY" "moves forward 1 commit(s)"
expect_file "$GITHUB_STEP_SUMMARY" "change 3"
done_test

new_state; deployed staging "$c2" 22 success; deployed production "$c3" 33 success
summary_of "release summary: an older commit is flagged as a rollback" 0 "$c2"
expect_output "::warning title=Rollback::"
expect_file "$GITHUB_STEP_SUMMARY" "rollback"
done_test

new_state; deployed staging "$c3" 31 failure; deployed staging "$c3" 32 failure
summary_of "release summary: a commit staging never deployed successfully is refused" nonzero "$c3"
expect_output "Staging never deployed"
done_test

new_state; deployed staging "$c_side" 41 success
summary_of "release summary: a commit that is not on main is refused" nonzero "$c_side"
expect_output "is not on main"
done_test

new_state
summary_of "release summary: a short or invalid SHA is refused" nonzero "abc123"
expect_output "full 40-character commit SHA"
done_test

echo
echo "$passed passed, $failed failed"
[[ "$failed" -eq 0 ]]
