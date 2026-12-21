# Account-wide resources shared by every environment:
#   - ECR repositories: images are built once and the same image is promoted staging → production
#   - GitHub OIDC provider: GitHub Actions gets short-lived AWS credentials, no stored access keys
#     (there can be only one provider per URL per account, so it lives here, not per environment)

terraform {
  required_version = ">= 1.10"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.73"
    }
  }

  # Bucket and region come from backend.hcl (see backend.hcl.example).
  backend "s3" {
    key          = "global/terraform.tfstate"
    encrypt      = true
    use_lockfile = true
  }
}

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project   = "cloudforge"
      Stack     = "global"
      ManagedBy = "terraform"
    }
  }
}

resource "aws_ecr_repository" "this" {
  for_each = toset(var.repositories)

  name = each.key
  # A tag always means the same image: a commit SHA can't be overwritten after it was tested.
  image_tag_mutability = "IMMUTABLE"

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "AES256"
  }
}

resource "aws_ecr_lifecycle_policy" "this" {
  for_each = aws_ecr_repository.this

  repository = each.value.name
  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Remove untagged layers left by interrupted pushes"
        selection = {
          tagStatus   = "untagged"
          countType   = "sinceImagePushed"
          countUnit   = "days"
          countNumber = 7
        }
        action = { type = "expire" }
      },
    ]
  })
}

# An AWS account can have only one OIDC provider per URL, and other projects in the account may
# already use it. Never import a provider another project depends on: destroying this stack would
# then delete it and break their pipelines. With create_github_oidc_provider = false, CloudForge only
# reads the existing provider; its deploy roles (modules/github-deploy-role) are CloudForge's own.
resource "aws_iam_openid_connect_provider" "github" {
  count = var.create_github_oidc_provider ? 1 : 0

  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

data "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"

  depends_on = [aws_iam_openid_connect_provider.github]

  lifecycle {
    postcondition {
      condition     = contains(self.client_id_list, "sts.amazonaws.com")
      error_message = "The account's GitHub OIDC provider must list the audience sts.amazonaws.com (used by aws-actions/configure-aws-credentials). Add it to the existing provider; don't create a second one."
    }
  }
}
