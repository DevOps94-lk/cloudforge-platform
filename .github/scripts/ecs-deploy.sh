#!/usr/bin/env bash
# Deploy one commit's verified images to a CloudForge ECS environment.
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
#   AWS_REGION    and AWS credentials (the GitHub OIDC deploy role).
#   DEPLOY_ROLLOUT_TIMEOUT (seconds, default 900), DEPLOY_POLL_INTERVAL (seconds, default 15).
#
# Terraform owns the cluster, the services and everything in the task definitions except the image.
# For each service, backend first (a new frontend must never call an older API):
#   1. take the family's latest task definition (picks up Terraform changes) and its tags
#   2. register a new revision that differs only in that one container's image
#   3. update the service and wait until ECS reports the rollout COMPLETED on that revision
# If a service fails (ECS's circuit breaker rolled it back, the rollout FAILED, timed out, or an AWS
# call failed), every service this run already changed is put back on its previous revision, and
# the script fails. Rolling back task definitions does NOT undo database migrations: Flyway
# migrations must stay backward compatible with the previous release (expand, then contract).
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

components=(backend frontend)
declare -A digest=([backend]="${BACKEND_IMAGE_DIGEST:-}" [frontend]="${FRONTEND_IMAGE_DIGEST:-}")
for component in "${components[@]}"; do
  [[ "${digest[$component]}" =~ ^sha256:[0-9a-f]{64}$ ]] \
    || { echo "::error::${component^^}_IMAGE_DIGEST must be a verified sha256 digest, got: '${digest[$component]}'"; exit 1; }
done

cluster="cloudforge-$environment"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
errfile=$(mktemp)
trap 'rm -f "$errfile"' EXIT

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

# running_commit: the commit the backend service runs now, or nothing when it can't be told.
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

# wait_for_rollout <service> <task-definition-arn>
#   0: COMPLETED on that revision with every task running
#   2: ECS rolled the service back to another revision (deployment circuit breaker)
#   1: rollout FAILED, timed out, or ECS could not be queried 3 times in a row
wait_for_rollout() {
  local service="$1" arn="$2" deadline=$((SECONDS + rollout_timeout)) errors=0 out primary td state running desired
  while ((SECONDS < deadline)); do
    if ! out=$(describe_service "$service"); then
      errors=$((errors + 1))
      ((errors < 3)) || return 1
      sleep "$poll_interval"
      continue
    fi
    errors=0
    primary=$(jq -r '[.deployments[] | select(.status == "PRIMARY")]
      | if length == 1 then .[0] | "\(.taskDefinition)\t\(.rolloutState // "UNKNOWN")\t\(.runningCount)\t\(.desiredCount)"
        else "" end' <<<"$out") || return 1
    if [[ -z "$primary" ]]; then
      echo "::error title=$service has no primary deployment::ECS reports no single PRIMARY deployment for $cluster/$service." >&2
      return 1
    fi
    IFS=$'\t' read -r td state running desired <<<"$primary"
    if [[ "$td" != "$arn" ]]; then
      echo "::error title=$service rolled back::ECS rolled $service back to $td: the new tasks did not become healthy. Check the service events and the /cloudforge/$cluster/$service logs." >&2
      return 2
    fi
    case "$state" in
      COMPLETED)
        if [[ "$running" == "$desired" ]]; then
          return 0
        fi
        ;;
      FAILED)
        echo "::error title=$service deployment failed::Rollout state FAILED on $arn. Check the service events." >&2
        return 1
        ;;
    esac
    echo "  $service: rollout $state ($running/$desired tasks running)"
    sleep "$poll_interval"
  done
  echo "::error title=$service deployment timed out::Not COMPLETED on $arn after ${rollout_timeout}s." >&2
  return 1
}

declare -A previous=()
updated=()

# deploy_component <component>: errexit does not apply inside it (it is called with ||), so every
# step returns explicitly.
deploy_component() {
  local component="$1" family="cloudforge-$environment-$1" image service td count input registered new_arn rc=0
  image="$registry/cloudforge-$component@${digest[$component]}"

  service=$(describe_service "$component") || return 1
  previous[$component]=$(jq -r '.taskDefinition' <<<"$service") || return 1

  # Resume a partially completed rollout. Manual runs still pick up new Terraform revisions.
  if [[ "$mode" == automatic ]]; then
    td=$(aws_call "describe active task definition" ecs describe-task-definition \
      --task-definition "${previous[$component]}" --output json) || return 1
    if jq -e --arg name "$component" --arg image "$image" \
        '[.taskDefinition.containerDefinitions[] | select(.name == $name) | .image] == [$image]' \
        >/dev/null <<<"$td"; then
      wait_for_rollout "$component" "${previous[$component]}" || return 1
      echo "| $component | \`$tag\` | \`${digest[$component]}\` | already healthy |" >>"$summary"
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

  aws_call "update-service $cluster/$component" ecs update-service --cluster "$cluster" --service "$component" \
    --task-definition "$new_arn" --query 'service.serviceArn' --output text >/dev/null || return 1
  updated+=("$component")

  wait_for_rollout "$component" "$new_arn" || rc=$?
  if [[ "$rc" -eq 0 ]]; then
    echo "✅ $component is running $tag"
    echo "| $component | \`$tag\` | \`${digest[$component]}\` | ✅ healthy |" >>"$summary"
  fi
  return "$rc"
}

# rollback: put every service this run changed back on the revision it ran before, newest first.
rollback() {
  local i component rc
  echo "::warning title=Rolling back::Restoring the previous task definition of: ${updated[*]:-nothing}"
  for ((i = ${#updated[@]} - 1; i >= 0; i--)); do
    component="${updated[i]}"
    rc=0
    aws_call "update-service $cluster/$component (rollback)" ecs update-service --cluster "$cluster" \
      --service "$component" --task-definition "${previous[$component]}" \
      --query 'service.serviceArn' --output text >/dev/null || rc=$?
    if [[ "$rc" -eq 0 ]]; then
      wait_for_rollout "$component" "${previous[$component]}" || rc=$?
    fi
    if [[ "$rc" -eq 0 ]]; then
      echo "↩️ $component is back on ${previous[$component]}"
      echo "| $component | previous | \`${previous[$component]##*/}\` | ↩️ rolled back |" >>"$summary"
    else
      echo "::error title=Rollback of $component incomplete::Restore ${previous[$component]} by hand (ECS console or Actions → Deploy with the previous commit)."
      echo "| $component | previous | \`${previous[$component]##*/}\` | ❌ rollback incomplete |" >>"$summary"
    fi
  done
  echo "::warning title=Database not rolled back::Task definitions were restored; database migrations of $tag (if any) stay applied."
}

{
  echo "### Deployment to \`$environment\` ($mode)"
  echo
  echo "| Service | Image tag | Digest | Result |"
  echo "|---|---|---|---|"
} >>"$summary"

# Automatic deployments only move forward along main's history.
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

for component in "${components[@]}"; do
  rc=0
  deploy_component "$component" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    echo "| $component | \`$tag\` | \`${digest[$component]}\` | ❌ failed |" >>"$summary"
    rollback
    exit 1
  fi
done
