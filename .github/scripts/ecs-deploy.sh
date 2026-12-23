#!/usr/bin/env bash
# Deploy one commit's verified images to a CloudForge ECS environment with ECS blue/green.
#
#   .github/scripts/ecs-deploy.sh <environment> <commit-sha>
#
# Environment:
#   BACKEND_IMAGE_DIGEST, FRONTEND_IMAGE_DIGEST
#       sha256:… manifest digests that verify-image-provenance.sh verified for <commit-sha>. Task
#       definitions reference <repository>@<digest>, so ECS runs exactly the verified bytes.
#   DEPLOY_MODE   automatic: CI after a push to main. Never moves the environment back to an older
#                 commit (an older run that finishes late, or a re-run of an old workflow, is skipped).
#                 manual (default): Actions → Deploy. Deploys the given commit, older or not
#                 (production promotion, rollback).
#   APP_URL       public address (CloudFront), required. Checked while the new version is baking: a
#                 release is complete only after it answered through the real public path.
#   AWS_REGION    and AWS credentials (the GitHub OIDC deploy role, a 60-minute session).
#   SMOKE_TEST_EMAIL, SMOKE_TEST_PASSWORD  a dedicated low-privilege user of the environment, for the
#                 signed-in check. Required for production; without it staging warns and skips that
#                 check. The password and the session token never reach a command line or the log.
#   DEPLOY_IGNORE_ACTIVE_ALARMS  true: start even though a deployment alarm is already in ALARM (ECS
#                 then ignores the alarms for this deployment). Only for deploying a fix by hand.
#   E2E_COMMAND   optional: the end-to-end journeys (e2e/, Playwright), run by bash after the release
#                 check while the previous version is still on standby. It gets APP_URL and
#                 EXPECTED_REVISION (this commit); a failure or timeout (DEPLOY_E2E_TIMEOUT, seconds,
#                 default 600) moves traffic back like a failed release check.
#   E2E_SUITE     which journeys E2E_COMMAND runs: full (staging only: writes requests with the E2E
#                 accounts) or limited (read-only). Production requires limited, so it never runs the
#                 write journeys and is never released without the read-only ones. A staging release
#                 qualifies for production only after full (output e2e_suite, used by deploy.yml).
#   DEPLOY_TIME_BUDGET (seconds this script may use, default 3000: the credentials last 3600 and the
#   steps before this one need some), DEPLOY_RECOVERY_RESERVE (seconds of that budget kept for moving
#   traffic back, default 900), DEPLOY_ROLLOUT_TIMEOUT (seconds until traffic must be on the new
#   version, default 900), DEPLOY_POLL_INTERVAL (seconds, default 15), DEPLOY_URL_RETRY_DELAY
#   (seconds, default 10).
#
# Terraform owns the cluster, the services (strategy BLUE_GREEN, bake time, alarms) and everything in
# the task definitions except the image. It creates the services with 0 tasks and a placeholder image
# and records the wanted task count in the service tag DesiredCount; deployments own the running
# revision and the count. The first release of a new environment starts its tasks (0 → DesiredCount).
# The deployment:
#   0. preflight, before any change: both services are BLUE_GREEN with rollback alarms enabled and a
#      DesiredCount tag, no deployment alarm is already in ALARM, and the bake time fits the time budget
#   1. backend, then frontend (a new frontend must never call an older API):
#        register a revision of the family's latest task definition with only the image changed,
#        update the service, and wait until ECS has moved production traffic to it ("green").
#        The previous revision ("blue") keeps running: the bake time has started.
#   2. while both bake, through CloudFront like a user: the page and a JavaScript bundle load, both
#      /version.json and /api/version name this commit (green answered, not blue), an anonymous
#      /api/users/me gets 401, and the smoke-test user can sign in and read its own profile;
#      then the end-to-end journeys (E2E_COMMAND), still during the bake
#   3. wait until ECS ends both deployments (bake time over, blue stopped)
#   4. confirm both services run exactly the verified digests
# A retry (cancelled or re-run) follows a deployment an earlier attempt started through to the end
# as well, so a release is never reported done while ECS could still roll it back. If that one has to
# be rolled back, the revision it replaced comes from ECS (the deployment's source service revision).
# Any failure moves traffic back: a deployment still baking is stopped with ROLLBACK (traffic returns
# to blue at once); one that already finished is redeployed with its previous revision, followed to
# the end and checked. A failed first release goes back to 0 tasks (nothing ran before it). ECS also rolls back by itself (circuit breaker, deployment alarm). Database migrations are NOT rolled back:
# Flyway migrations must stay backward compatible with the previous release (expand, then contract).
set -euo pipefail
shopt -s inherit_errexit

environment="${1:?usage: $0 <environment> <commit-sha>}"
tag="${2:?usage: $0 <environment> <commit-sha>}"

# Inputs arrive from workflow_dispatch: validate before they reach any command.
[[ "$environment" =~ ^[a-z][a-z0-9-]{1,20}$ ]] || { echo "::error::Invalid environment: $environment"; exit 1; }
[[ "$tag" =~ ^[0-9a-f]{40}$ ]] || { echo "::error::Image tag must be a full 40-character commit SHA, got: $tag"; exit 1; }
: "${AWS_REGION:?AWS_REGION must be set}"
mode="${DEPLOY_MODE:-manual}"
[[ "$mode" == automatic || "$mode" == manual ]] || { echo "::error::DEPLOY_MODE must be automatic or manual, got: $mode"; exit 1; }
rollout_timeout="${DEPLOY_ROLLOUT_TIMEOUT:-900}"
poll_interval="${DEPLOY_POLL_INTERVAL:-15}"
url_retry_delay="${DEPLOY_URL_RETRY_DELAY:-10}"
time_budget="${DEPLOY_TIME_BUDGET:-3000}"
recovery_reserve="${DEPLOY_RECOVERY_RESERVE:-900}"
e2e_command="${E2E_COMMAND:-}"
e2e_timeout="${DEPLOY_E2E_TIMEOUT:-600}"
e2e_suite="${E2E_SUITE:-}"
case "$e2e_suite" in
  "" | full | limited) ;;
  *) echo "::error::E2E_SUITE must be full, limited or empty, got: $e2e_suite"; exit 1 ;;
esac
if [[ -n "$e2e_command" && -z "$e2e_suite" ]]; then
  echo "::error::E2E_COMMAND is set but E2E_SUITE is not: say which journeys run (full or limited)."
  exit 1
fi
if [[ "$environment" == production && ( -z "$e2e_command" || "$e2e_suite" != limited ) ]]; then
  echo "::error::Production runs exactly the read-only end-to-end journeys: set E2E_SUITE=limited (the full suite writes data). Got: '${e2e_suite:-none}'."
  exit 1
fi
for value in "$rollout_timeout" "$poll_interval" "$url_retry_delay" "$time_budget" "$recovery_reserve" "$e2e_timeout"; do
  [[ "$value" =~ ^[0-9]+$ ]] || { echo "::error::Deployment timings must be whole seconds, got: $value"; exit 1; }
done
ignore_alarms="${DEPLOY_IGNORE_ACTIVE_ALARMS:-false}"
[[ "$ignore_alarms" == true || "$ignore_alarms" == false ]] \
  || { echo "::error::DEPLOY_IGNORE_ACTIVE_ALARMS must be true or false, got: $ignore_alarms"; exit 1; }
smoke_email="${SMOKE_TEST_EMAIL:-}"
smoke_password="${SMOKE_TEST_PASSWORD:-}"
if [[ -n "$smoke_email" && -z "$smoke_password" ]]; then
  echo "::error::SMOKE_TEST_EMAIL is set but SMOKE_TEST_PASSWORD is not."
  exit 1
fi
if [[ "$environment" == production && -z "$smoke_email" ]]; then
  echo "::error::Production needs the smoke-test user (SMOKE_TEST_EMAIL, SMOKE_TEST_PASSWORD): a release is checked with a signed-in user before it counts."
  exit 1
fi
app_url="${APP_URL:-}"
if [[ -z "$app_url" ]]; then
  echo "::error::APP_URL must be set: a release is complete only after its public check (and staging qualifies releases for production)."
  exit 1
fi
# Every wait ends before the credentials do. Moving forward may use the budget minus the recovery
# reserve; moving traffic back may use all of it.
budget_end=$((SECONDS + time_budget))
# The image tag Terraform puts in the task definitions it registers (infra/modules/app/ecs.tf): a
# service whose revision has it has never run a release.
placeholder_tag="not-deployed-by-terraform"
forward_limit() {
  local limit="$1" left=$((budget_end - recovery_reserve - SECONDS))
  ((left < limit)) && limit=$left
  echo $((limit > 0 ? limit : 0))
}
recovery_limit() {
  local limit="$1" left=$((budget_end - SECONDS))
  ((left < limit)) && limit=$left
  echo $((limit > 0 ? limit : 0))
}

components=(backend frontend)
declare -A digest=([backend]="${BACKEND_IMAGE_DIGEST:-}" [frontend]="${FRONTEND_IMAGE_DIGEST:-}")
for component in "${components[@]}"; do
  [[ "${digest[$component]}" =~ ^sha256:[0-9a-f]{64}$ ]] \
    || { echo "::error::${component^^}_IMAGE_DIGEST must be a verified sha256 digest, got: '${digest[$component]}'"; exit 1; }
done

cluster="cloudforge-$environment"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
work=$(mktemp -d)
errfile="$work/aws-error"
trap 'rm -rf "$work"' EXIT

account=$(aws sts get-caller-identity --query Account --output text)
registry="$account.dkr.ecr.$AWS_REGION.amazonaws.com"

# aws_call <what> <aws arguments…>: runs the AWS CLI; on failure reports AWS's own message.
aws_call() {
  local what="$1"
  shift
  if aws "$@" 2>"$errfile"; then
    return 0
  fi
  echo "::error title=AWS request failed::$what: $(tr '\n' ' ' <"$errfile")" >&2
  return 1
}

# describe_service <service>: prints the service JSON. Fails when it is missing or not ACTIVE.
describe_service() {
  local service="$1" out
  out=$(aws_call "describe-services $cluster/$service" ecs describe-services \
    --cluster "$cluster" --services "$service" --output json) || return 1
  if ! jq -e '(.failures | length) == 0 and (.services | length) == 1 and .services[0].status == "ACTIVE"' \
      >/dev/null <<<"$out"; then
    echo "::error title=ECS service not found::$cluster/$service is missing or not active: $(jq -c '.failures' <<<"$out")" >&2
    return 1
  fi
  jq '.services[0]' <<<"$out"
}

# deployment_state <deployment-arn>: prints "<status>\t<lifecycle stage>\t<reason>".
deployment_state() {
  local out
  out=$(aws_call "describe-service-deployments" ecs describe-service-deployments \
    --service-deployment-arns "$1" --output json) || return 1
  jq -er '.serviceDeployments | if length == 1 then .[0]
      | "\(.status)\t\(.lifecycleStage // "-")\t\(.statusReason // "" | gsub("[\t\n]"; " "))"
    else error("not found") end' <<<"$out" 2>/dev/null \
    || { echo "::error title=Deployment not found::ECS does not know $1" >&2; return 1; }
}

# wait_for <component> <deployment-arn> <goal>
#   goal traffic:  production traffic is on the new revision (bake time running, or finished)
#   goal done:     ECS finished the deployment (SUCCESSFUL)
#   goal reverted: ECS finished a requested rollback (ROLLBACK_SUCCESSFUL)
# Returns 0 when reached, 2 when ECS rolled the deployment back (or it was stopped) on its own,
# 1 on ROLLBACK_FAILED, a timeout, or 3 failed AWS calls in a row.
wait_for() {
  local component="$1" arn="$2" goal="$3" timeout="${4:-$rollout_timeout}" deadline errors=0 state status stage reason
  deadline=$((SECONDS + timeout))
  while ((SECONDS < deadline)); do
    if ! state=$(deployment_state "$arn"); then
      errors=$((errors + 1))
      ((errors < 3)) || return 1
      sleep "$poll_interval"
      continue
    fi
    errors=0
    IFS=$'\t' read -r status stage reason <<<"$state"
    case "$goal:$status" in
      traffic:SUCCESSFUL | done:SUCCESSFUL | reverted:ROLLBACK_SUCCESSFUL) return 0 ;;
      traffic:IN_PROGRESS)
        case "$stage" in POST_PRODUCTION_TRAFFIC_SHIFT | BAKE_TIME | CLEAN_UP) return 0 ;; esac ;;
      *:ROLLBACK_FAILED)
        echo "::error title=$component rollback failed::$arn: $reason" >&2
        return 1 ;;
      traffic:ROLLBACK_* | done:ROLLBACK_* | traffic:STOP* | done:STOP*)
        echo "::error title=$component rolled back by ECS::$status ($reason). The new tasks were unhealthy or the deployment alarm fired: check the service events and the /cloudforge/$cluster/$component logs." >&2
        return 2 ;;
    esac
    echo "  $component: $status ${stage/#-/}"
    sleep "$poll_interval"
  done
  echo "::error title=$component deployment timed out::$arn did not reach '$goal' within ${timeout}s." >&2
  return 1
}

# Per component: previous (task definition before this run), deployment (ARN this run must see
# through), started (1 when this run started that deployment; empty when an earlier attempt did;
# "recovered" once rollback learned that attempt's previous revision from ECS).
# tracked lists components with a deployment, in the order they were started or found.
# before: the service's deployment ARN before this run changed it, so the new one can be told apart.
# previous_count: the service's task count before this run; target: its DesiredCount tag (preflight).
# busy: 1 when the service's current deployment had not ended when this run started (preflight).
declare -A previous=() deployment=() started=() before=() previous_count=() target=() busy=()
tracked=()
bake_minutes=0 # longest bake time of the two services (preflight)

# desired_count_target <component>: the task count Terraform wants, from the service tag DesiredCount
# (Terraform creates the service with 0 tasks and leaves the count to deployments).
desired_count_target() {
  local out count
  out=$(aws_call "describe-services $cluster/$1 (tags)" ecs describe-services \
    --cluster "$cluster" --services "$1" --include TAGS --output json) || return 1
  count=$(jq -r '[.services[0].tags[]? | select(.key == "DesiredCount") | .value] | first // empty' <<<"$out")
  if [[ ! "$count" =~ ^[1-9][0-9]?$ ]]; then
    echo "::error title=No task count::$cluster/$1 has no valid DesiredCount tag (got '${count:-none}'). Apply the environment's Terraform first." >&2
    return 1
  fi
  echo "$count"
}

# runs_this_release <component> <service-json>: the service's task definition runs this run's image.
runs_this_release() {
  local td
  td=$(aws_call "describe-task-definition (running)" ecs describe-task-definition \
    --task-definition "$(jq -r '.taskDefinition' <<<"$2")" --output json) || return 1
  jq -e --arg name "$1" --arg image "$registry/cloudforge-$1@${digest[$1]}" \
    '[.taskDefinition.containerDefinitions[] | select(.name == $name) | .image] == [$image]' >/dev/null <<<"$td"
}

# preflight: before any change, refuse what would make the deployment unsafe or unfinishable.
preflight() {
  local component service bake names alarms firing arn state
  for component in "${components[@]}"; do
    service=$(describe_service "$component") || return 1
    target[$component]=$(desired_count_target "$component") || return 1
    # A deployment that has not ended yet: an interrupted attempt of this release is followed (in
    # start_component, manual runs too); anything else must end first, or this run would start a
    # second deployment on top of it and lose the revision to roll back to.
    arn=$(jq -r '.currentServiceDeployment // empty' <<<"$service")
    if [[ -n "$arn" ]]; then
      state=$(deployment_state "$arn") || return 1
      case "${state%%$'\t'*}" in
        PENDING | IN_PROGRESS | STOP_REQUESTED | ROLLBACK_REQUESTED | ROLLBACK_IN_PROGRESS)
          if ! runs_this_release "$component" "$service"; then
            echo "::error title=Deployment still running::$cluster/$component is still in deployment $arn (${state%%$'\t'*}) of another version. Wait until it ends (ECS console → service → Deployments), then run again." >&2
            return 1
          fi
          busy[$component]=1 ;;
      esac
    fi
    if [[ "$(jq -r '.deploymentConfiguration.strategy // "ROLLING"' <<<"$service")" != BLUE_GREEN ]]; then
      echo "::error title=Not a blue/green service::$cluster/$component does not use the BLUE_GREEN strategy. Apply the environment's Terraform first." >&2
      return 1
    fi
    if ! jq -e '.deploymentConfiguration.alarms | .enable == true and .rollback == true and (.alarmNames | length) > 0' \
        >/dev/null <<<"$service"; then
      echo "::error title=No rollback alarm::$cluster/$component has no deployment alarm with rollback enabled. Apply the environment's Terraform first." >&2
      return 1
    fi
    bake=$(jq -r '.deploymentConfiguration.bakeTimeInMinutes // "0" | tonumber' <<<"$service") || return 1
    ((bake > bake_minutes)) && bake_minutes=$bake
    names+=$(jq -r '.deploymentConfiguration.alarms.alarmNames[]' <<<"$service")$'\n'
  done

  # Both switches (a few minutes each) and the bake time must fit before the recovery reserve.
  if ((bake_minutes * 60 + 600 > time_budget - recovery_reserve)); then
    echo "::error title=Bake time too long::A bake time of $bake_minutes minutes does not fit the $((time_budget / 60))-minute budget of the deploy credentials (with $((recovery_reserve / 60)) minutes kept for recovery). Lower deployment_bake_time_minutes in Terraform." >&2
    return 1
  fi

  # The journeys should end while blue is still on standby; after the bake a failure still moves
  # traffic back, but by redeploying blue (slower).
  if [[ -n "$e2e_command" ]] && ((bake_minutes * 60 < e2e_timeout)); then
    echo "::warning title=Bake shorter than the end-to-end timeout::Bake time ${bake_minutes} min, journeys may take up to $((e2e_timeout / 60)) min: a late failure redeploys the previous version instead of switching back at once."
  fi

  # An alarm already in ALARM when a deployment starts is ignored by ECS for that whole deployment.
  mapfile -t names < <(sort -u <<<"$names" | sed '/^$/d')
  alarms=$(aws_call "describe-alarms" cloudwatch describe-alarms --alarm-names "${names[@]}" --output json) || return 1
  if ! jq -e --argjson n "${#names[@]}" '(.MetricAlarms | length) == $n' >/dev/null <<<"$alarms"; then
    echo "::error title=Deployment alarm missing::Expected the alarms ${names[*]}, CloudWatch returned $(jq -c '[.MetricAlarms[].AlarmName]' <<<"$alarms")." >&2
    return 1
  fi
  firing=$(jq -r '[.MetricAlarms[] | select(.StateValue == "ALARM") | .AlarmName] | join(", ")' <<<"$alarms")
  if [[ -n "$firing" ]]; then
    if [[ "$ignore_alarms" != true ]]; then
      echo "::error title=Deployment alarm already firing::$firing is in ALARM. ECS ignores alarms that are already firing when a deployment starts, so this release would have no automatic rollback. Fix the cause first, or deploy the fix by hand with ignore_active_alarms (no alarm protection for that deployment)." >&2
      return 1
    fi
    echo "::warning title=Alarm protection off::$firing is in ALARM and ignore_active_alarms is set: ECS will not roll this deployment back on alarms."
  fi
}

# find_deployment <component> <not-this-arn>: prints the service's current deployment ARN once it
# differs from <not-this-arn>. update-service returns before ECS records the new deployment (its
# service.currentServiceDeployment is still null), so the ARN is read from describe-services. The
# deploy workflow runs one deployment per environment at a time, so a new ARN is ours.
find_deployment() {
  local component="$1" old="$2" service arn attempt attempts
  attempts=$((poll_interval > 0 ? 120 / poll_interval : 8))
  ((attempts >= 8)) || attempts=8
  for ((attempt = 1; attempt <= attempts; attempt++)); do
    service=$(describe_service "$component") || return 1
    arn=$(jq -r '.currentServiceDeployment // empty' <<<"$service")
    if [[ "$arn" == arn:* && "$arn" != "$old" ]]; then
      echo "$arn"
      return 0
    fi
    sleep "$poll_interval"
  done
  echo "::error title=No deployment started::ECS recorded no new service deployment for $component after update-service (current: '${arn:-none}')." >&2
  return 1
}

# track <component> <deployment-arn> <started-here>
track() {
  deployment[$1]="$2"
  started[$1]="$3"
  tracked+=("$1")
}

# start_component <component>: register the new revision, start the blue/green deployment and wait
# until production traffic is on it. errexit does not apply inside it (it is called with ||), so
# every step returns explicitly.
start_component() {
  local component="$1" family="cloudforge-$environment-$1" image service td count input registered new_arn arn
  local scale=()
  image="$registry/cloudforge-$component@${digest[$component]}"

  service=$(describe_service "$component") || return 1
  previous[$component]=$(jq -r '.taskDefinition' <<<"$service") || return 1
  before[$component]=$(jq -r '.currentServiceDeployment // empty' <<<"$service") || return 1
  previous_count[$component]=$(jq -r '.desiredCount' <<<"$service") || return 1

  # Resume a partially completed run (cancelled or re-run). An attempt of this release that is still
  # deploying is always followed (preflight: busy), so a re-run never stacks a second deployment on it.
  # Otherwise only automatic runs resume: a manual run of a live commit deploys it again, which picks
  # up new Terraform revisions. A service with 0 tasks is not live, whatever its revision says (a
  # failed first release goes back to 0 tasks on the new revision).
  if [[ -n "${busy[$component]:-}" || ( "$mode" == automatic && "${previous_count[$component]}" != 0 ) ]]; then
    if runs_this_release "$component" "$service"; then
      arn=$(jq -r '.currentServiceDeployment // empty' <<<"$service")
      # Ownership: only a deployment that had not ended when this run started (busy) belongs to an
      # interrupted attempt of this release, and only that one may be rolled back by this run. A
      # deployment that already finished (this commit released earlier, possibly long ago) is not
      # touched: a failed check then fails the run without reverting a release it did not make.
      if [[ -n "$arn" && -n "${busy[$component]:-}" ]]; then
        # It may still be baking and roll back: follow it to the end like our own (finish_component);
        # its previous revision comes from ECS if a rollback is needed (recover_previous).
        track "$component" "$arn" ""
        wait_for "$component" "$arn" traffic "$(forward_limit "$rollout_timeout")" || return $?
        echo "🟢 $component: already switched by an earlier attempt; following $arn to the end"
      else
        echo "| $component | \`$tag\` | \`${digest[$component]}\` | already live |" >>"$summary"
      fi
      return 0
    fi
  fi

  td=$(aws_call "describe-task-definition $family" ecs describe-task-definition \
    --task-definition "$family" --include TAGS --output json) || return 1
  count=$(jq --arg name "$component" '[.taskDefinition.containerDefinitions[] | select(.name == $name)] | length' <<<"$td") || return 1
  if [[ "$count" != 1 ]]; then
    echo "::error title=Unexpected task definition::$family must have exactly one container named $component, found $count." >&2
    return 1
  fi

  # Change one container's image; keep everything else, including the resource tags (aws:* tags are
  # reserved and can't be set). Drop the read-only fields describe returns but register rejects.
  # $name, $image and $tags are jq variables, so the program is single-quoted on purpose.
  # shellcheck disable=SC2016
  input=$(jq --arg name "$component" --arg image "$image" '
      ((.tags // []) | map(select(.key | startswith("aws:") | not))) as $tags
      | .taskDefinition
      | .containerDefinitions |= map(if .name == $name then .image = $image else . end)
      | del(.taskDefinitionArn, .revision, .status, .requiresAttributes, .compatibilities,
            .registeredAt, .registeredBy, .deregisteredAt)
      | if ($tags | length) > 0 then .tags = $tags else . end' <<<"$td") || return 1

  registered=$(aws_call "register-task-definition $family" ecs register-task-definition \
    --cli-input-json "$input" --output json) || return 1
  if ! jq -e --arg name "$component" --arg image "$image" \
      '[.taskDefinition.containerDefinitions[] | select(.name == $name) | .image] == [$image]' >/dev/null <<<"$registered"; then
    echo "::error title=Image not updated::The registered revision of $family does not run $image." >&2
    return 1
  fi
  new_arn=$(jq -r '.taskDefinition.taskDefinitionArn' <<<"$registered") || return 1
  echo "Registered $new_arn ($image)"

  if [[ "${previous_count[$component]}" != "${target[$component]}" ]]; then
    scale=(--desired-count "${target[$component]}")
    if [[ "${previous_count[$component]}" == 0 ]]; then
      echo "::notice title=First release of $component::No tasks ran yet (Terraform creates the service with 0): this deployment starts ${target[$component]}."
    else
      echo "Task count of $component: ${previous_count[$component]} → ${target[$component]} (DesiredCount tag)"
    fi
  fi
  aws_call "update-service $cluster/$component" ecs update-service --cluster "$cluster" --service "$component" \
    --task-definition "$new_arn" "${scale[@]}" --output text --query 'service.serviceName' >/dev/null || return 1
  # Tracked before its ARN is known: from here on the service has changed, and a failure must undo it.
  track "$component" "" 1
  arn=$(find_deployment "$component" "${before[$component]}") || return 1
  deployment[$component]="$arn"
  echo "Started $arn"

  wait_for "$component" "$arn" traffic "$(forward_limit "$rollout_timeout")" || return $?
  echo "🟢 $component: production traffic is on $tag (bake time running, previous version on standby)"
}

# http_get <url> <body-file> [curl options…]: prints "<status> <content type>"; "000 -" when the
# request failed.
http_get() {
  local url="$1" body="$2" out
  shift 2
  out=$(curl -s -o "$body" -w '%{http_code} %{content_type}' --max-time 10 "$@" "$url" 2>/dev/null) || true
  echo "${out:-000 -}"
}

# release_checks: one pass of every check, through CloudFront like a user. Prints why it failed on
# stdout; workflow commands for the runner go to fd 3 (check_release points it at the real stdout).
#   - the page and one of its JavaScript bundles load (with the right content types)
#   - /version.json and /api/version name this commit: green answered, not blue (a 200 alone proves
#     nothing, nginx answers unknown paths with the page)
#   - /api/users/me refuses an anonymous caller (401)
#   - with the smoke-test user: login works and /api/users/me returns that user (backend + database)
release_checks() {
  local body="$work/body" res status asset token
  res=$(http_get "$app_url/" "$body")
  [[ "$res" == "200 text/html"* ]] || { echo "page: $res"; return 1; }
  asset=$(grep -oE '/assets/[A-Za-z0-9._-]+\.js' "$body" | head -n 1 || true)
  [[ -n "$asset" ]] || { echo "page: no /assets/*.js bundle referenced"; return 1; }
  res=$(http_get "$app_url$asset" "$body")
  [[ "$res" == 200\ *javascript* ]] || { echo "bundle $asset: $res"; return 1; }

  res=$(http_get "$app_url/version.json" "$body")
  jq -e --arg tag "$tag" '.revision == $tag' "$body" >/dev/null 2>&1 \
    || { echo "frontend version: $res, $(head -c 100 "$body" | tr -d '\n') (expected revision $tag)"; return 1; }
  res=$(http_get "$app_url/api/version" "$body")
  jq -e --arg tag "$tag" '.revision == $tag' "$body" >/dev/null 2>&1 \
    || { echo "backend version: $res, $(head -c 100 "$body" | tr -d '\n') (expected revision $tag)"; return 1; }

  res=$(http_get "$app_url/api/users/me" "$body")
  [[ "${res%% *}" == 401 ]] || { echo "anonymous /api/users/me: $res (expected 401)"; return 1; }

  [[ -n "$smoke_email" ]] || return 0
  # The password and the token never appear on a command line or in the log: request bodies and
  # headers go through stdin.
  res=$(jq -n --arg email "$smoke_email" --arg password "$smoke_password" '{email: $email, password: $password}' \
    | http_get "$app_url/api/auth/login" "$body" -X POST -H 'Content-Type: application/json' --data-binary @-)
  status="${res%% *}"
  [[ "$status" == 200 ]] || { echo "smoke-test login: HTTP $status"; return 1; }
  token=$(jq -r '.accessToken // empty' "$body" 2>/dev/null || true)
  [[ -n "$token" ]] || { echo "smoke-test login: no access token in the response"; return 1; }
  echo "::add-mask::$token" >&3
  res=$(printf 'Authorization: Bearer %s\n' "$token" | http_get "$app_url/api/users/me" "$body" -H @-)
  jq -e --arg email "$smoke_email" '(.email | ascii_downcase) == ($email | ascii_downcase)' "$body" >/dev/null 2>&1 \
    || { echo "authenticated /api/users/me: $res, not the smoke-test user"; return 1; }
}

# check_release: run release_checks until they pass (routing can take a moment), up to 6 times.
check_release() {
  local attempt why
  exec 3>&1
  for attempt in 1 2 3 4 5 6; do
    if why=$(release_checks); then
      echo "release check $attempt: passed"
      echo "| release check | $app_url | | ✅ page + bundle, both versions = \`$tag\`, API 401 anonymous${smoke_email:+, test user signed in} |" >>"$summary"
      [[ -n "$smoke_email" ]] || echo "| release check | | | ⚠️ no smoke-test user: login and data reads not checked, so this release cannot be promoted |" >>"$summary"
      return 0
    fi
    echo "release check $attempt: $why"
    sleep "$url_retry_delay"
  done
  echo "::error title=Release check failed::$app_url: $why" >&2
  return 1
}

# run_e2e: the end-to-end journeys against the new version, while the previous one is on standby.
# Credentials reach them through the environment (never the command line).
run_e2e() {
  local limit status=0
  if [[ -z "$e2e_command" ]]; then
    echo "| end-to-end | | | ⏭️ not configured (E2E_COMMAND) |" >>"$summary"
    return 0
  fi
  limit=$(forward_limit "$e2e_timeout")
  echo "Running the end-to-end journeys (at most ${limit}s)"
  # The journeys only talk to the public URL: they get no AWS credentials.
  env -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY -u AWS_SESSION_TOKEN \
    APP_URL="$app_url" EXPECTED_REVISION="$tag" \
    timeout --kill-after=30 "$limit" bash -c "$e2e_command" || status=$?
  if [[ "$status" -eq 0 ]]; then
    echo "| end-to-end | $app_url | | ✅ journeys passed |" >>"$summary"
    return 0
  fi
  if [[ "$status" -eq 124 ]]; then
    echo "::error title=End-to-end tests timed out::The journeys did not finish within ${limit}s." >&2
  else
    echo "::error title=End-to-end tests failed::The journeys failed (exit $status); see their output above." >&2
  fi
  return 1
}

# finish_component <component>: wait until ECS ends the deployment (bake time over, blue stopped),
# whether this attempt or an earlier one started it.
finish_component() {
  local component="$1" service bake
  [[ -n "${deployment[$component]:-}" ]] || return 0 # live before this run, no deployment to follow
  service=$(describe_service "$component") || return 1
  bake=$(jq -r '.deploymentConfiguration.bakeTimeInMinutes // "0" | tonumber' <<<"$service") || return 1
  wait_for "$component" "${deployment[$component]}" "done" \
    "$(forward_limit $((bake * 60 + rollout_timeout)))" || return $?
  echo "✅ $component is running $tag"
  echo "| $component | \`$tag\` | \`${digest[$component]}\` | ✅ live, bake time passed |" >>"$summary"
}

# running_revision <component>: the task definition the service runs now.
running_revision() {
  local service
  service=$(describe_service "$1") || return 1
  jq -r '.taskDefinition' <<<"$service"
}

# confirm_running: after both deployments ended, each service must run exactly the verified image.
# Only then does the release count (and staging record it for production).
confirm_running() {
  local component td image service count
  for component in "${components[@]}"; do
    service=$(describe_service "$component") || return 1
    count=$(jq -r '.desiredCount' <<<"$service") || return 1
    if [[ "$count" == 0 ]]; then
      echo "::error title=No tasks::$cluster/$component runs 0 tasks: nothing serves this release." >&2
      return 1
    fi
    if [[ "$count" != "${target[$component]}" ]]; then
      echo "::warning title=Task count differs::$cluster/$component runs $count tasks, its DesiredCount tag says ${target[$component]}. The next release applies the tag."
    fi
    td=$(running_revision "$component") || return 1
    image=$(aws_call "describe-task-definition $td" ecs describe-task-definition --task-definition "$td" --output json \
      | jq -r --arg name "$component" '[.taskDefinition.containerDefinitions[] | select(.name == $name) | .image] | first // empty') \
      || return 1
    if [[ "$image" != "$registry/cloudforge-$component@${digest[$component]}" ]]; then
      echo "::error title=Unexpected image running::$cluster/$component runs '$image' ($td), not the verified $registry/cloudforge-$component@${digest[$component]}." >&2
      return 1
    fi
    confirm_tasks "$component" "$td" "$count" || return 1
  done
  echo "| running tasks | | | ✅ every task runs the verified digest and is a healthy load balancer target |" >>"$summary"
}

# confirm_tasks <component> <task-definition> <desired>: the configuration is not the evidence, the
# tasks are. Every running task must be on that revision with the verified image digest (as ECS
# resolved it for the task), none pending, exactly <desired> of them, and each a healthy target of
# the service's load balancer. Retried briefly: ECS and the ALB report with a few seconds' delay.
confirm_tasks() {
  local component="$1" td="$2" desired="$3" deadline service arns tasks wrong ips ip groups group healthy problem
  deadline=$((SECONDS + $(forward_limit $((rollout_timeout < 120 ? rollout_timeout : 120)))))
  while :; do
    problem=""
    service=$(describe_service "$component") || return 1
    if ! jq -e --argjson n "$desired" '.runningCount == $n and (.pendingCount // 0) == 0' >/dev/null <<<"$service"; then
      problem=$(jq -r --argjson n "$desired" '"\(.runningCount) running, \(.pendingCount // 0) pending, \($n) wanted"' <<<"$service")
    else
      arns=$(aws_call "list-tasks $cluster/$component" ecs list-tasks --cluster "$cluster" --service-name "$component" \
        --desired-status RUNNING --query 'taskArns' --output json) || return 1
      mapfile -t arns < <(jq -r '.[]' <<<"$arns")
      if ((${#arns[@]} != desired)); then
        problem="${#arns[@]} tasks listed, $desired wanted"
      else
        tasks=$(aws_call "describe-tasks $cluster/$component" ecs describe-tasks --cluster "$cluster" \
          --tasks "${arns[@]}" --output json) || return 1
        wrong=$(jq -r --arg name "$component" --arg digest "${digest[$component]}" --arg td "$td" '
            [.tasks[] | select(.lastStatus != "RUNNING" or .taskDefinitionArn != $td
              or ([.containers[] | select(.name == $name) | .imageDigest] != [$digest]))
             | "\(.taskArn | split("/") | last) (\(.lastStatus), \(.taskDefinitionArn | split("/") | last), \([.containers[] | select(.name == $name) | .imageDigest // "no digest"] | join(" ")))"]
            | join(", ")' <<<"$tasks") || return 1
        mapfile -t ips < <(jq -r '.tasks[].attachments[]?.details[]? | select(.name == "privateIPv4Address") | .value' <<<"$tasks")
        # ECS alternates the two target groups between releases: the live tasks may be in either.
        mapfile -t groups < <(jq -r '.loadBalancers[] | .targetGroupArn, (.advancedConfiguration.alternateTargetGroupArn // empty)' <<<"$service" | sort -u)
        healthy=""
        for group in "${groups[@]}"; do
          healthy+=$(aws_call "describe-target-health" elbv2 describe-target-health --target-group-arn "$group" \
            --query "TargetHealthDescriptions[?TargetHealth.State=='healthy'].Target.Id" --output text) || return 1
          healthy+=$'\t'
        done
        if [[ -n "$wrong" ]]; then
          problem="tasks not on the verified release: $wrong"
        elif ((${#ips[@]} != desired)); then
          problem="${#ips[@]} task addresses found, $desired wanted"
        else
          for ip in "${ips[@]}"; do
            [[ $'\t'"$healthy"$'\t' == *[[:space:]]"$ip"[[:space:]]* ]] || problem+="${problem:+, }$ip is not a healthy target"
          done
        fi
      fi
    fi
    [[ -n "$problem" ]] || { echo "✅ $component: $desired tasks run the verified digest and are healthy targets"; return 0; }
    if ((SECONDS >= deadline)); then
      echo "::error title=$component tasks not confirmed::$problem" >&2
      return 1
    fi
    echo "  $component: waiting for the tasks ($problem)"
    sleep "$poll_interval"
  done
}

# rollback: move every tracked service back to the revision it ran before, newest first, and check
# the result. Uses the recovery reserve of the time budget.
rollback() {
  local i component arn state status rc now note target
  echo "::warning title=Rolling back::Moving traffic back to the previous version of: ${tracked[*]:-nothing}"
  for ((i = ${#tracked[@]} - 1; i >= 0; i--)); do
    component="${tracked[i]}"
    arn="${deployment[$component]}"
    rc=0
    note=""
    if [[ -z "${started[$component]}" && -n "$arn" ]] && recover_previous "$component" "$arn"; then
      started[$component]=recovered
    fi
    if [[ -n "${started[$component]}" && "${previous_count[$component]:-}" == 0 ]]; then
      rollback_first_release "$component"
      continue
    fi
    # update-service succeeded but the new deployment's ARN was not seen yet: look once more.
    [[ -n "$arn" ]] || arn=$(find_deployment "$component" "${before[$component]}") || arn=""
    if [[ -n "$arn" ]]; then
      state=$(deployment_state "$arn") || rc=1
      status="${state%%$'\t'*}"
    else
      status=UNKNOWN # no deployment to stop: deploy the previous revision again (below)
    fi
    if [[ "$rc" -eq 0 ]]; then
      case "$status" in
        ROLLBACK_SUCCESSFUL) ;; # ECS already did it
        ROLLBACK_REQUESTED | ROLLBACK_IN_PROGRESS)
          wait_for "$component" "$arn" reverted "$(recovery_limit "$rollout_timeout")" || rc=1 ;;
        PENDING | IN_PROGRESS)
          # Still baking: the previous revision is running, so traffic returns to it at once.
          aws_call "stop-service-deployment $component (rollback)" ecs stop-service-deployment \
            --service-deployment-arn "$arn" --stop-type ROLLBACK --output text >/dev/null || rc=1
          [[ "$rc" -ne 0 ]] || wait_for "$component" "$arn" reverted "$(recovery_limit "$rollout_timeout")" || rc=1 ;;
        *)
          # Finished (bake time over, previous tasks gone) or stopped: deploy the previous revision
          # again, as a new blue/green deployment, and follow it to the end.
          if [[ -z "${started[$component]}" ]]; then
            note="finished in an earlier attempt, and ECS did not name the revision it replaced"
            rc=1
          else
            aws_call "update-service $cluster/$component (rollback)" ecs update-service --cluster "$cluster" \
              --service "$component" --task-definition "${previous[$component]}" \
              --output text --query 'service.serviceName' >/dev/null || rc=1
            [[ "$rc" -ne 0 ]] || arn=$(find_deployment "$component" "${arn:-${before[$component]}}") || rc=1
            [[ "$rc" -ne 0 ]] || wait_for "$component" "$arn" traffic "$(recovery_limit "$rollout_timeout")" || rc=1
            [[ "$rc" -ne 0 ]] || wait_for "$component" "$arn" "done" "$(recovery_limit $((bake_minutes * 60 + rollout_timeout)))" \
              || { rc=1; note="the previous revision serves traffic, but its deployment $arn had not finished"; }
          fi ;;
      esac
    fi
    # Check what actually runs now.
    if [[ "$rc" -eq 0 ]]; then
      now=$(running_revision "$component") || rc=1
      if [[ "$rc" -eq 0 && -n "${started[$component]}" && "$now" != "${previous[$component]}" ]]; then
        note="it runs $now, expected ${previous[$component]}"
        rc=1
      fi
    fi
    if [[ "$rc" -eq 0 ]]; then
      echo "↩️ $component is back on $now"
      echo "| $component | previous | \`${now##*/}\` | ↩️ rolled back |" >>"$summary"
    else
      if [[ -n "${started[$component]}" ]]; then target="${previous[$component]}"; else target="the revision it ran before $tag"; fi
      echo "::error title=Rollback of $component incomplete::${note:-see the errors above}. Restore $target by hand (ECS console → service → Deployments, or Actions → Deploy with the previous commit)."
      echo "| $component | previous | \`${target##*/}\` | ❌ rollback incomplete${note:+: $note} |" >>"$summary"
    fi
  done
  echo "::warning title=Database not rolled back::Traffic is back on the previous version; database migrations of $tag (if any) stay applied."
}

# recover_previous <component> <deployment-arn>: an earlier attempt (cancelled or timed out) started
# this deployment, so this run never saw what ran before it. ECS recorded it: the deployment's source
# service revision names the task definition it replaced. Its task count is NOT used: once the
# deployment finished, ECS reports the source scaled down to 0. A first release is recognised by the
# source running Terraform's placeholder image instead. Sets previous (and previous_count 0 for a
# first release); fails when ECS does not name exactly one source revision.
recover_previous() {
  local component="$1" arn="$2" out src revision td image
  out=$(aws_call "describe-service-deployments $component (source revision)" ecs describe-service-deployments \
    --service-deployment-arns "$arn" --output json) || return 1
  src=$(jq -r '.serviceDeployments[0].sourceServiceRevisions // [] | if length == 1 then .[0].arn // empty else empty end' <<<"$out") || return 1
  if [[ "$src" != arn:* ]]; then
    echo "::warning title=Previous revision unknown::ECS names no single source revision for $arn."
    return 1
  fi
  revision=$(aws_call "describe-service-revisions $component" ecs describe-service-revisions \
    --service-revision-arns "$src" --output json) || return 1
  td=$(jq -r 'if (.serviceRevisions | length) == 1 then .serviceRevisions[0].taskDefinition // empty else empty end' <<<"$revision") || return 1
  if [[ "$td" != arn:* ]]; then
    echo "::warning title=Previous revision unknown::ECS returned no task definition for $src."
    return 1
  fi
  image=$(aws_call "describe-task-definition $td" ecs describe-task-definition --task-definition "$td" --output json \
    | jq -r --arg name "$component" '[.taskDefinition.containerDefinitions[] | select(.name == $name) | .image] | first // empty') \
    || return 1
  previous[$component]="$td"
  if [[ "$image" == *:"$placeholder_tag" ]]; then
    previous_count[$component]=0
    echo "$component: an earlier attempt started the first release (it replaced Terraform's placeholder ${td##*/}), according to ECS"
  else
    echo "$component: an earlier attempt replaced ${td##*/}, according to ECS"
  fi
}

# wait_for_no_tasks <component>: until the service runs and starts no task (recovery time budget).
wait_for_no_tasks() {
  local component="$1" deadline service counts
  deadline=$((SECONDS + $(recovery_limit "$rollout_timeout")))
  while :; do
    service=$(describe_service "$component") || return 1
    counts=$(jq -r '"\(.runningCount // 0) running, \(.pendingCount // 0) pending"' <<<"$service") || return 1
    [[ "$counts" == "0 running, 0 pending" ]] && return 0
    ((SECONDS < deadline)) || { echo "::warning title=$component tasks still running::$counts" >&2; return 1; }
    echo "  $component: stopping the first release ($counts)"
    sleep "$poll_interval"
  done
}

# rollback_first_release <component>: before this run the service ran 0 tasks (a new environment),
# and its previous revision is Terraform's placeholder, whose image does not exist: redeploying it
# can never become healthy. Going back means 0 tasks again, which also ends whatever the new
# deployment still runs.
rollback_first_release() {
  local component="$1" service count="" rc=0 note=""
  aws_call "update-service $cluster/$component (rollback to 0 tasks)" ecs update-service --cluster "$cluster" \
    --service "$component" --desired-count 0 --output text --query 'service.serviceName' >/dev/null || rc=1
  if [[ "$rc" -eq 0 ]] && service=$(describe_service "$component"); then
    count=$(jq -r '.desiredCount' <<<"$service") || count=""
    [[ "$count" == 0 ]] || { rc=1; note="its desired count is still ${count:-unknown}"; }
  else
    rc=1
  fi
  # The setting is not enough: the release only counts as stopped once ECS has no task left.
  if [[ "$rc" -eq 0 ]] && ! wait_for_no_tasks "$component"; then
    rc=1
    note="its desired count is 0, but tasks were still running or pending"
  fi
  if [[ "$rc" -eq 0 ]]; then
    echo "↩️ $component is back to 0 tasks (first release: nothing ran before it)"
    echo "| $component | previous | 0 tasks | ↩️ first release stopped |" >>"$summary"
  else
    echo "::error title=Rollback of $component incomplete::Could not stop the first release${note:+ ($note)}. Set the service's desired count to 0 by hand (ECS console → service → Update) and check that its tasks stop."
    echo "| $component | previous | 0 tasks | ❌ rollback incomplete |" >>"$summary"
  fi
}

fail() {
  echo "| ${1:-deployment} | \`$tag\` | | ❌ failed |" >>"$summary"
  rollback
  exit 1
}

{
  echo "### Deployment to \`$environment\` ($mode, blue/green)"
  echo
  echo "| Service | Image tag | Digest | Result |"
  echo "|---|---|---|---|"
} >>"$summary"

# Automatic deployments only move forward along main's history. A new environment runs Terraform's
# placeholder tag (no commit): prints nothing, so the first release always goes ahead.
running_commit() {
  local service td image tags
  service=$(describe_service backend) || return 1
  td=$(aws_call "describe-task-definition" ecs describe-task-definition \
    --task-definition "$(jq -r '.taskDefinition' <<<"$service")" --output json) || return 1
  image=$(jq -r '.taskDefinition.containerDefinitions[] | select(.name == "backend") | .image' <<<"$td")
  if [[ "$image" == *@sha256:* ]]; then
    tags=$(aws_call "describe-images" ecr describe-images --repository-name cloudforge-backend \
      --image-ids imageDigest="${image##*@}" --query 'imageDetails[0].imageTags' --output json) || return 1
    jq -r 'map(select(test("^[0-9a-f]{40}$"))) | first // empty' <<<"$tags"
  elif [[ "${image##*:}" =~ ^[0-9a-f]{40}$ ]]; then
    echo "${image##*:}"
  fi
}
if [[ "$mode" == automatic ]]; then
  current=$(running_commit) || exit 1
  if [[ -n "$current" && "$current" != "$tag" ]] && git cat-file -e "$current^{commit}" 2>/dev/null \
      && git merge-base --is-ancestor "$tag" "$current"; then
    echo "::notice title=Deployment skipped::$environment already runs $current, which is newer than $tag."
    echo "| all | \`$tag\` | | ⏭️ superseded by \`$current\` |" >>"$summary"
    echo "superseded=true" >>"${GITHUB_OUTPUT:-/dev/null}"
    exit 0
  fi
fi

preflight || { echo "| preflight | \`$tag\` | | ❌ refused, nothing changed |" >>"$summary"; exit 1; }
for component in "${components[@]}"; do
  start_component "$component" || fail "$component"
done
check_release || fail "release check"
run_e2e || fail "end-to-end tests"
for component in "${components[@]}"; do
  finish_component "$component" || fail "$component"
done
confirm_running || fail "running images"

# Only a release whose check included the signed-in user may be promoted (deploy.yml records the
# staging receipt only with this output) ...
if [[ -n "$smoke_email" ]]; then
  echo "signed_in=true" >>"${GITHUB_OUTPUT:-/dev/null}"
fi
# ... and, on staging, only one that also passed the full end-to-end journeys. The read-only suite
# alone (a new staging before its fixtures exist) does not qualify a release for production.
if [[ -n "$e2e_command" ]]; then
  echo "e2e_suite=$e2e_suite" >>"${GITHUB_OUTPUT:-/dev/null}"
fi
if [[ "$environment" == staging && ( -z "$e2e_command" || "$e2e_suite" != full ) ]]; then
  echo "| end-to-end | | | ⚠️ the full journeys did not run (E2E_SUITE=${e2e_suite:-none}): this release cannot be promoted |" >>"$summary"
fi
