variable "region" {
  type    = string
  default = "ap-south-1"
}

variable "github_repository" {
  description = "Repository allowed to deploy, as owner@owner-id/repo@repo-id (GitHub's immutable OIDC subject)."
  type        = string
  default     = "DevOps94-lk@207823658/cloudforge-platform@1496546530"
}

variable "image_tag" {
  description = "Commit SHA whose images are already in ECR (first apply only; the CD workflow deploys after that)."
  type        = string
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

# Keep true for a real production. Set false in terraform.tfvars only for a short-lived test
# production that must be destroyable: it removes ALB and RDS deletion protection, the final database
# snapshot and the 30-day secret recovery window.
variable "deletion_protection" {
  type    = bool
  default = true
}
