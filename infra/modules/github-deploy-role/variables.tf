variable "name" {
  description = "Role name."
  type        = string
}

variable "oidc_provider_arn" {
  description = "The account's GitHub OIDC provider (created by infra/global)."
  type        = string
}

variable "github_repository" {
  description = "Repository as it appears in the OIDC subject: owner@owner-id/repo@repo-id."
  type        = string

  validation {
    condition     = can(regex("^[^/@:*]+@[0-9]+/[^/@:*]+@[0-9]+$", var.github_repository))
    error_message = "Use owner@owner-id/repo@repo-id. Get it from: gh api repos/<owner>/<repo>/actions/oidc/customization/sub (sub_claim_prefix, without \"repo:\")."
  }
}

variable "github_environment" {
  description = "GitHub environment whose jobs may assume this role, e.g. staging."
  type        = string
}

variable "ecr_repository_arns" {
  type = list(string)
}

variable "allow_image_push" {
  description = "Allow pushing images (only for the environment where images are first deployed)."
  type        = bool
  default     = false
}

variable "ecs_service_arns" {
  type = list(string)
}

variable "passable_role_arns" {
  type = list(string)
}

variable "deployment_alarm_arns" {
  description = "Blue/green rollback alarms the deploy pipeline checks before it starts."
  type        = list(string)
}
