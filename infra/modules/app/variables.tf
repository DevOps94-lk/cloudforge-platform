variable "name" {
  description = "Name prefix, e.g. cloudforge-staging."
  type        = string
}

variable "vpc_id" {
  type = string
}

variable "public_subnet_ids" {
  description = "Subnets for the tasks (public IP for outbound calls; inbound only from the load balancer)."
  type        = list(string)
}

variable "private_subnet_ids" {
  description = "Subnets for the internal load balancer."
  type        = list(string)
}

variable "backend_security_group_id" {
  description = "Created outside this module because the database admits it too."
  type        = string
}

# ---- images ------------------------------------------------------------------------------------

variable "backend_repository_url" {
  type = string
}

variable "frontend_repository_url" {
  type = string
}

# ---- database ----------------------------------------------------------------------------------

variable "database_jdbc_url" {
  type = string
}

variable "database_username" {
  type = string
}

variable "database_password_secret_arn" {
  type = string
}

# ---- sizing ------------------------------------------------------------------------------------

variable "backend_cpu" {
  description = "Fargate CPU units (1024 = 1 vCPU)."
  type        = number
  default     = 512
}

variable "backend_memory" {
  description = "MiB. The JVM uses 75% of it for the heap."
  type        = number
  default     = 1024
}

# Task counts: written to each service's DesiredCount tag. The Deploy workflow applies them with the
# next release (Terraform creates the services with 0 tasks and then leaves the count alone).
variable "backend_desired_count" {
  type    = number
  default = 1

  validation {
    condition     = var.backend_desired_count >= 1
    error_message = "backend_desired_count must be at least 1."
  }
}

variable "frontend_cpu" {
  type    = number
  default = 256
}

variable "frontend_memory" {
  type    = number
  default = 512
}

variable "frontend_desired_count" {
  type    = number
  default = 1

  validation {
    condition     = var.frontend_desired_count >= 1
    error_message = "frontend_desired_count must be at least 1."
  }
}

variable "use_fargate_spot" {
  description = "Run on Fargate Spot (about 70% cheaper; tasks can be interrupted). Fine for staging."
  type        = bool
  default     = false
}

# ---- edge --------------------------------------------------------------------------------------

variable "domain_name" {
  description = "Custom domain (e.g. app.example.com). Null: use the CloudFront address."
  type        = string
  default     = null
}

variable "acm_certificate_arn" {
  description = "ACM certificate for domain_name, issued in us-east-1. Required with domain_name."
  type        = string
  default     = null

  validation {
    condition     = (var.acm_certificate_arn == null) == (var.domain_name == null)
    error_message = "Set domain_name and acm_certificate_arn together, or neither."
  }
}

variable "waf_auth_requests_per_5_minutes" {
  description = "Per-IP limit on /api/auth/* (login, refresh, register, password reset)."
  type        = number
  default     = 100
}

variable "waf_requests_per_5_minutes" {
  description = "Per-IP limit on all requests."
  type        = number
  default     = 3000
}

variable "cloudfront_price_class" {
  description = "PriceClass_200 includes India and the rest of Asia; PriceClass_All adds South America and Oceania."
  type        = string
  default     = "PriceClass_200"
}

# ---- operations --------------------------------------------------------------------------------

variable "bootstrap_admin_email" {
  description = "Creates the first platform administrator. Unset after the first sign-in."
  type        = string
  default     = null
}

variable "smoke_test_email" {
  description = "Creates the deployment smoke-test user (ENGINEER, no team) on a new database, so an environment's first release can pass the signed-in release check. Keep it set: an existing account is never changed."
  type        = string
  default     = null
}

variable "mock_provisioning_worker" {
  description = "Run the provisioning worker with the simulated (MOCK) Kubernetes namespace provider, which never touches a cloud. For staging's end-to-end journey only; production keeps the worker off."
  type        = bool
  default     = false
}

variable "jwt_secret_version" {
  description = "Increase to generate a new JWT signing key (signs everyone out)."
  type        = number
  default     = 1
}

variable "log_retention_days" {
  type    = number
  default = 30
}

variable "container_insights" {
  description = "ECS Container Insights metrics (billed per metric)."
  type        = bool
  default     = false
}

variable "deletion_protection" {
  description = "Protect the load balancer from deletion."
  type        = bool
  default     = true
}

variable "secret_recovery_window_days" {
  description = "Days a deleted secret can be restored. 0 deletes immediately (lets a test environment be recreated)."
  type        = number
  default     = 30
}

# ---- deployments -------------------------------------------------------------------------------

variable "deployment_bake_time_minutes" {
  description = "Blue/green: minutes the previous version keeps running after traffic moved to the new one, for instant rollback (by ECS on an alarm, or by the deploy pipeline)."
  type        = number
  default     = 10

  validation {
    condition     = var.deployment_bake_time_minutes >= 5 && var.deployment_bake_time_minutes <= 15
    error_message = "Use 5 to 15 minutes: the public check needs a few minutes of bake time, and the whole deployment (both switches, the bake, and a rollback if needed) must finish within the deploy role's 60-minute session."
  }
}

variable "rollback_alarm_5xx_per_minute" {
  description = "A service rolls back automatically when its targets return more 5xx responses than this in each of 2 consecutive minutes."
  type        = number
  default     = 5
}
