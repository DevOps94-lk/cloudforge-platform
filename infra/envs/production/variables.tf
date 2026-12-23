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

# Safeguards of a real production: keep the defaults. Only a short-lived test production that must
# be destroyable sets them in terraform.tfvars (see terraform.tfvars.example). Each one is separate:
# for example, keep the final snapshot while turning deletion protection off to decommission.
variable "deletion_protection" {
  description = "Refuse to delete the database and the load balancer."
  type        = bool
  default     = true
}

variable "database_final_snapshot" {
  description = "Take a final database snapshot when the database is deleted."
  type        = bool
  default     = true
}

variable "secret_recovery_window_days" {
  description = "Days deleted secrets can be restored (0: delete at once, so the environment can be recreated right away)."
  type        = number
  default     = 30
}
