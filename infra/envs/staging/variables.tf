variable "region" {
  type    = string
  default = "ap-south-1"
}

variable "github_repository" {
  description = "Repository allowed to deploy, as owner@owner-id/repo@repo-id (GitHub's immutable OIDC subject)."
  type        = string
  default     = "DevOps94-lk@207823658/cloudforge-platform@1496546530"
}

variable "domain_name" {
  type    = string
  default = null
}

variable "acm_certificate_arn" {
  type    = string
  default = null
}

variable "bootstrap_admin_email" {
  type    = string
  default = null
}

variable "smoke_test_email" {
  description = "Deployment smoke-test user, created on the first start of a new database (password in Secrets Manager)."
  type        = string
  default     = null
}
