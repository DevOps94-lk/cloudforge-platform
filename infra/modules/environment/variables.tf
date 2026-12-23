variable "environment" {
  description = "Environment name; also the GitHub environment allowed to deploy it."
  type        = string

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,20}$", var.environment))
    error_message = "Lowercase letters, digits and hyphens, starting with a letter."
  }
}

variable "github_repository" {
  description = "Repository allowed to deploy, as it appears in the OIDC subject: owner@owner-id/repo@repo-id."
  type        = string
}

variable "allow_image_push" {
  description = "Whether this environment's deploy role may push images (true only where images are first deployed)."
  type        = bool
}

variable "vpc_cidr" {
  type    = string
  default = "10.20.0.0/16"
}

variable "enable_flow_logs" {
  type    = bool
  default = false
}

variable "database_instance_class" {
  type    = string
  default = "db.t4g.micro"
}

variable "database_multi_az" {
  type    = bool
  default = false
}

variable "database_backup_retention_days" {
  type    = number
  default = 7
}

variable "backend_desired_count" {
  type    = number
  default = 1
}

variable "frontend_desired_count" {
  type    = number
  default = 1
}

variable "use_fargate_spot" {
  type    = bool
  default = false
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

variable "mock_provisioning_worker" {
  description = "Provisioning worker with the simulated Kubernetes provider (staging end-to-end journey)."
  type        = bool
  default     = false
}

variable "log_retention_days" {
  type    = number
  default = 30
}

# Three independent safeguards (all on by default). Turning one off never turns off another.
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
  description = "Days deleted secrets (database password, JWT key, bootstrap admin) can be restored; 0 deletes at once."
  type        = number
  default     = 30
}
