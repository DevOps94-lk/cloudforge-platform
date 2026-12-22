#!/usr/bin/env bash
# Pause and resume the staging environment, so it costs nothing between work sessions.
#
#   infra/scripts/staging.sh status        list the staging resources that still exist (read-only)
#   infra/scripts/staging.sh down          destroy staging (asks before changing anything)
#   infra/scripts/staging.sh up [commit]   recreate staging running <commit> (default: origin/main)
#
# Needs terraform, aws and git, AWS credentials for the account, and infra/envs/staging/backend.hcl
# plus terraform.tfvars (see their .example files).
#
# What `down` removes: everything in infra/envs/staging (ECS, ALB, CloudFront, WAF, RDS with its
# data, secrets, alarms, the GitHub deploy role). Staging has no deletion protection and no final
# database snapshot, so the database contents are lost.
# What stays: the shared stacks (Terraform state bucket, KMS key, ECR images, GitHub OIDC provider,
# infra/bootstrap and infra/global), which cost almost nothing.
#
# Before `down`, set the repository variable CD_STAGING_ENABLED to false (Settings → Secrets and
# variables → Actions → Variables), or a merge to main would try to deploy to a missing staging.
set -euo pipefail

dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../envs/staging" && pwd)"
region="ap-south-1"

die() { echo "ERROR: $*" >&2; exit 1; }

confirm() {
  local phrase="$1" answer
  read -r -p "Type '$phrase' to continue: " answer
  [[ "$answer" == "$phrase" ]] || die "Cancelled, nothing changed."
}

preflight() {
  for tool in terraform aws git; do
    command -v "$tool" >/dev/null || die "$tool is not installed or not on PATH."
  done
  [[ -f "$dir/backend.hcl" ]] || die "Missing $dir/backend.hcl (copy backend.hcl.example and fill it in)."
  [[ -f "$dir/terraform.tfvars" ]] || die "Missing $dir/terraform.tfvars (copy terraform.tfvars.example)."
  aws sts get-caller-identity --query Arn --output text >/dev/null \
    || die "No working AWS credentials (aws sts get-caller-identity failed)."
  terraform -chdir="$dir" init -input=false -backend-config=backend.hcl >/dev/null \
    || die "terraform init failed."
}

# status: resources tagged Project=cloudforge, Environment=staging, in both regions it uses
# (CloudFront and its WAF live in us-east-1), counted by type. ECS task definitions are left out:
# old revisions stay listed after a destroy but cost nothing.
status() {
  local arns
  arns=$(for r in "$region" us-east-1; do
    aws resourcegroupstaggingapi get-resources --region "$r" \
      --tag-filters Key=Project,Values=cloudforge Key=Environment,Values=staging \
      --query 'ResourceTagMappingList[].ResourceARN' --output text | tr '\t' '\n'
  done | grep -v ':task-definition/' || true)
  if [[ -z "$arns" ]]; then
    echo "  None: staging is fully removed."
    return 0
  fi
  # arn:aws:<service>:<region>:<account>:<type>[/:]<name> -> "<service> <type>"
  awk -F: '{ split($6, t, "/"); print "  " $3 " " t[1] }' <<<"$arns" | sort | uniq -c
  echo "(Deleted resources can stay listed for a few minutes.)"
}

down() {
  preflight
  echo "This destroys staging, including its database. Shared resources (ECR images, state) stay."
  read -r -p "Is the repository variable CD_STAGING_ENABLED set to false? (yes/no): " answer
  [[ "$answer" == yes ]] || die "Set CD_STAGING_ENABLED to false first, then run this again."

  local plan="$dir/destroy.tfplan"
  # shellcheck disable=SC2064 # expanded now on purpose: $plan is local to this function
  trap "rm -f '$plan'" EXIT
  terraform -chdir="$dir" plan -destroy -input=false -out=destroy.tfplan
  confirm "destroy staging"
  terraform -chdir="$dir" apply -input=false destroy.tfplan
  echo
  echo "Staging destroyed. Remaining tagged resources:"
  status
}

up() {
  preflight
  local tag="${1:-}"
  if [[ -z "$tag" ]]; then
    git fetch --quiet origin main
    tag=$(git rev-parse origin/main)
  fi
  [[ "$tag" =~ ^[0-9a-f]{40}$ ]] || die "Give a full 40-character commit SHA, got: $tag"

  # Both images must already be in ECR (pushed by CI for that commit on main).
  local repo
  for repo in cloudforge-backend cloudforge-frontend; do
    aws ecr describe-images --region "$region" --repository-name "$repo" --image-ids "imageTag=$tag" \
      --query 'imageDetails[0].imageTags' --output text >/dev/null 2>&1 \
      || die "$repo:$tag is not in ECR. Use a commit whose CI run on main published images."
  done
  echo "Images for $tag found in ECR."

  if ! grep -Eq '^[[:space:]]*bootstrap_admin_email[[:space:]]*=[[:space:]]*"[^"]+@[^"]+"' "$dir/terraform.tfvars"; then
    echo "WARNING: bootstrap_admin_email is not set in terraform.tfvars. The new database is empty,"
    echo "         so there will be no admin user to sign in with."
  fi

  local plan="$dir/up.tfplan"
  # shellcheck disable=SC2064 # expanded now on purpose: $plan is local to this function
  trap "rm -f '$plan'" EXIT
  terraform -chdir="$dir" plan -input=false -var "image_tag=$tag" -out=up.tfplan
  confirm "create staging"
  terraform -chdir="$dir" apply -input=false up.tfplan

  echo
  echo "Staging is up, running $tag at: $(terraform -chdir="$dir" output -raw url)"
  cat <<'EOF'
Next (by hand):
  1. GitHub → Settings → Environments → staging: set APP_URL to the URL above if it changed
     (a new CloudFront distribution gets a new address).
  2. Sign in as the bootstrap admin (password in the Secrets Manager secret named by
     `terraform output bootstrap_admin_secret_name`) and create the smoke-test user again
     (ENGINEER, no team, no manager) with the password stored in SMOKE_TEST_PASSWORD.
  3. Set the repository variable CD_STAGING_ENABLED to true.
EOF
}

case "${1:-}" in
  status) aws sts get-caller-identity --query Arn --output text >/dev/null || die "No working AWS credentials."
          echo "Staging resources:"; status ;;
  down) down ;;
  up) up "${2:-}" ;;
  *) sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
