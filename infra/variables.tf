variable "prefix" {
  description = "Name prefix for every resource, e.g. \"sandbox-\"."
  type        = string
  default     = "sandbox-"
}

variable "extra_tags" {
  description = "Additional tags for all taggable resources."
  type        = map(string)
  default     = {}
}

# ---------- AWS ----------
variable "aws_region" {
  type = string
}

variable "aws_profile" {
  description = "Local AWS CLI profile."
  type        = string
  default     = "default"
}

variable "create_oidc_provider" {
  description = "Create the GitHub OIDC provider. Set false if the account already has one (only one per URL is allowed)."
  type        = bool
  default     = true
}

# ---------- GitHub ----------
variable "github_owner" {
  description = "GitHub user or org that owns the repo."
  type        = string
}

variable "github_oidc_immutable_subject" {
  description = "Repo uses GitHub's immutable OIDC sub format (owner@id/repo@id). See infra/aws.tf."
  type        = bool
  default     = true
}

variable "github_repo" {
  description = "Repository name (without owner)."
  type        = string
}

variable "github_environment" {
  type    = string
  default = "dev"
}

variable "allowed_branches" {
  description = "Branches allowed to deploy to the GitHub environment."
  type        = list(string)
  default     = ["test", "main"]
}

# ---------- Databricks ----------
variable "databricks_host" {
  description = "Workspace URL, e.g. https://dbc-xxxx.cloud.databricks.com"
  type        = string
}

variable "databricks_profile" {
  description = "Profile in ~/.databrickscfg used by Terraform (a workspace admin)."
  type        = string
  default     = "DEFAULT"
}

# ---------- Stand-in API defaults (placeholders only) ----------
# These only seed the FIRST secret version. Real values are set with the AWS CLI
# afterwards and are never seen by Terraform (see README Step 3).
variable "old_api_placeholder_url" {
  type    = string
  default = "https://httpbin.org/basic-auth/CHANGE_ME/CHANGE_ME"
}

variable "new_api_placeholder_url" {
  type    = string
  default = "https://httpbin.org/bearer"
}

variable "databricks_account_id" {
  description = "Databricks account ID (not a secret; shown by `databricks auth describe`). Used to name the SP's access-control rule set."
  type        = string
}
