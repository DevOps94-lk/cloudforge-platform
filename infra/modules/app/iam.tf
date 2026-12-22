# Three roles, each with only what it needs:
#   execution role     - used by ECS itself to pull images, write logs and read the secrets
#   backend task role  - the backend's own AWS identity (credentials rotate automatically; nothing
#                        stored). Empty today: provisioning providers are disabled. Grant cloud
#                        permissions here when a provider is switched to real mode.
#   frontend           - no task role: NGINX makes no AWS calls
#   load-balancer role - used by ECS itself during a blue/green deployment to move the listener
#                        rules' weights between a service's two target groups (ecs.tf, alb.tf)

data "aws_iam_policy_document" "ecs_tasks_assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }

    # Only ECS tasks of this account (confused-deputy protection).
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }
  }
}

resource "aws_iam_role" "execution" {
  name               = "${var.name}-ecs-execution"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
}

resource "aws_iam_role_policy_attachment" "execution" {
  role       = aws_iam_role.execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

data "aws_iam_policy_document" "execution_secrets" {
  statement {
    sid       = "ReadOwnSecrets"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = local.backend_secret_arns
  }
}

resource "aws_iam_role_policy" "execution_secrets" {
  name   = "read-app-secrets"
  role   = aws_iam_role.execution.id
  policy = data.aws_iam_policy_document.execution_secrets.json
}

resource "aws_iam_role" "backend_task" {
  name               = "${var.name}-backend-task"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
}

# ---- blue/green traffic shifting ---------------------------------------------------------------

data "aws_iam_policy_document" "ecs_service_assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ecs.amazonaws.com"]
    }

    # The trust policy AWS documents for this role has no conditions. An aws:SourceAccount
    # condition (as on the task roles) is worth adding once a real deployment confirms ECS sends
    # it here: if it didn't, every blue/green deployment would fail to shift traffic.
  }
}

resource "aws_iam_role" "load_balancer_traffic" {
  name               = "${var.name}-ecs-lb-traffic"
  assume_role_policy = data.aws_iam_policy_document.ecs_service_assume.json
}

# AWS-managed policy for exactly this purpose (ECS infrastructure role for load balancers).
resource "aws_iam_role_policy_attachment" "load_balancer_traffic" {
  role       = aws_iam_role.load_balancer_traffic.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonECSInfrastructureRolePolicyForLoadBalancers"
}
