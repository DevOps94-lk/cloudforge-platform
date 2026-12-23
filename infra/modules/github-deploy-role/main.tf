# IAM role that a GitHub Actions deployment job assumes through OIDC: short-lived credentials, no
# access keys stored in GitHub.
#
# Trust is scoped to ONE repository AND one GitHub environment
# (repo:<owner>@<owner-id>/<repo>@<repo-id>:environment:<env>). GitHub uses this ID-based subject for
# repositories created, renamed or transferred after 15 July 2026, so a deleted and re-registered
# owner or repository name can't assume the role.
# A job only gets that subject when it declares `environment: <env>`, so the environment's
# protection rules (required reviewers, branch restrictions) run before AWS credentials exist.
# Trusting a whole organisation or every branch is the documented failure mode this avoids.

data "aws_iam_policy_document" "trust" {
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [var.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.github_repository}:environment:${var.github_environment}"]
    }
  }
}

resource "aws_iam_role" "this" {
  name                 = var.name
  assume_role_policy   = data.aws_iam_policy_document.trust.json
  max_session_duration = 3600
}

data "aws_region" "current" {}

locals {
  # arn:…:service/<cluster>/<service> → arn:…:cluster/<cluster>
  cluster_arns = distinct([for arn in var.ecs_service_arns : replace(arn, "/:service\\/([^/]+)\\/.*$/", ":cluster/$1")])
}

data "aws_iam_policy_document" "deploy" {
  statement {
    sid     = "StagingReleaseReceipts"
    actions = var.github_environment == "staging" ? ["ssm:GetParameter", "ssm:PutParameter"] : ["ssm:GetParameter"]
    resources = [
      "arn:${split(":", var.oidc_provider_arn)[1]}:ssm:${data.aws_region.current.region}:${split(":", var.oidc_provider_arn)[4]}:parameter/cloudforge/staging/releases/*"
    ]
  }

  statement {
    sid       = "EcrLogin"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"] # this action has no resource-level permissions
  }

  # Pull is always allowed (a deployment checks that the image exists); push only where images are
  # built. Production promotes images that were already pushed and tested in staging.
  statement {
    sid = "EcrRead"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:DescribeImages",
      "ecr:GetDownloadUrlForLayer",
    ]
    resources = var.ecr_repository_arns
  }

  dynamic "statement" {
    for_each = var.allow_image_push ? [1] : []

    content {
      sid = "EcrPush"
      actions = [
        "ecr:CompleteLayerUpload",
        "ecr:InitiateLayerUpload",
        "ecr:PutImage",
        "ecr:UploadLayerPart",
      ]
      resources = var.ecr_repository_arns
    }
  }

  # Task definitions have no resource-level permissions for these actions.
  statement {
    sid = "TaskDefinitions"
    actions = [
      "ecs:DescribeTaskDefinition",
      "ecs:ListTagsForResource", # describe-task-definition --include TAGS
      "ecs:RegisterTaskDefinition",
    ]
    resources = ["*"]
  }

  # A new revision keeps the family's tags (ecs-deploy.sh). Tagging is allowed only as part of
  # registering a task definition, never on an existing resource.
  statement {
    sid       = "TagNewTaskDefinitions"
    actions   = ["ecs:TagResource"]
    resources = ["*"]

    condition {
      test     = "StringEquals"
      variable = "ecs:CreateAction"
      values   = ["RegisterTaskDefinition"]
    }
  }

  statement {
    sid = "UpdateOwnServices"
    actions = [
      "ecs:DescribeServices",
      "ecs:ListTagsForResource", # describe-services --include TAGS: the DesiredCount tag Terraform sets
      "ecs:UpdateService",
    ]
    resources = var.ecs_service_arns
  }

  # Blue/green: follow a deployment of these services, and move its traffic back to the previous
  # version when the pipeline's checks fail during bake time (ecs-deploy.sh).
  # arn:…:service/<cluster>/<service> → arn:…:service-deployment/<cluster>/<service>/<id>
  statement {
    sid = "OwnServiceDeployments"
    actions = [
      "ecs:DescribeServiceDeployments",
      "ecs:StopServiceDeployment",
    ]
    # AWS requires both resource types for these actions: the service and its service deployments.
    resources = concat(
      var.ecs_service_arns,
      [for arn in var.ecs_service_arns : "${replace(arn, ":service/", ":service-deployment/")}/*"],
    )
  }

  # Retry recovery: a re-run that has to roll back a deployment an earlier attempt started learns the
  # revision it replaced from ECS (the deployment's source service revision → its task definition).
  # arn:…:service/<cluster>/<service> → arn:…:service-revision/<cluster>/<service>/<id>
  statement {
    sid     = "OwnServiceRevisions"
    actions = ["ecs:DescribeServiceRevisions"]
    # AWS requires both resource types for this action: the service and its service revisions.
    resources = concat(
      var.ecs_service_arns,
      [for arn in var.ecs_service_arns : "${replace(arn, ":service/", ":service-revision/")}/*"],
    )
  }

  # Preflight: a deployment alarm already in ALARM would be ignored by ECS for the whole deployment.
  # Scoped to the environment's own alarms (DescribeAlarms supports alarm resources; only composite
  # alarms would need "*").
  statement {
    sid       = "ReadDeploymentAlarms"
    actions   = ["cloudwatch:DescribeAlarms"]
    resources = var.deployment_alarm_arns
  }

  # After a release: the running tasks themselves (revision, resolved image digest, address) are the
  # evidence, not the service settings. DescribeTasks is scoped to this cluster's tasks. ListTasks has
  # no task-level resource (its resource type is container-instance, which Fargate has none of), so it
  # is limited with the ecs:cluster condition key instead. Both from the AWS service authorization
  # reference (servicereference.us-east-1.amazonaws.com/v1/ecs/ecs.json).
  statement {
    sid       = "ReadOwnTasks"
    actions   = ["ecs:DescribeTasks"]
    resources = [for c in local.cluster_arns : "${replace(c, ":cluster/", ":task/")}/*"]
  }

  statement {
    sid       = "ListOwnTasks"
    actions   = ["ecs:ListTasks"]
    resources = ["*"]

    condition {
      test     = "ArnEquals"
      variable = "ecs:cluster"
      values   = local.cluster_arns
    }
  }

  # Each task must be a healthy load balancer target. DescribeTargetHealth supports no resource-level
  # permission (AWS service authorization reference: no resource types), so "*"; it is read-only.
  statement {
    sid       = "ReadTargetHealth"
    actions   = ["elasticloadbalancing:DescribeTargetHealth"]
    resources = ["*"]
  }

  # Registering a task definition hands its roles to ECS; only these roles, only to ECS tasks.
  statement {
    sid       = "PassTaskRoles"
    actions   = ["iam:PassRole"]
    resources = var.passable_role_arns

    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ecs-tasks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role_policy" "deploy" {
  name   = "deploy"
  role   = aws_iam_role.this.id
  policy = data.aws_iam_policy_document.deploy.json
}
