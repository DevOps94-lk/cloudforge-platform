variable "region" {
  description = "AWS region for the shared resources. Use the same region as the environments."
  type        = string
  default     = "ap-south-1"
}

variable "repositories" {
  description = "ECR repositories, one per deployable image."
  type        = list(string)
  default     = ["cloudforge-backend", "cloudforge-frontend"]
}

variable "create_github_oidc_provider" {
  description = <<-EOT
    Create the account's GitHub Actions OIDC provider (token.actions.githubusercontent.com).
    Set to false when the account already has one: an account can have only one, and another
    project may depend on it. CloudForge then only reads the existing provider.
  EOT
  type        = bool
  default     = true
}
