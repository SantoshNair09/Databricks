# ---------------------------------------------------------------------------
# New API (OneStream stand-in): Databricks side of newapi-check.yml
#
# GitHub Actions reads the PAT from AWS Secrets Manager and writes it into this
# secret scope; the validation notebook reads it with dbutils.secrets.
# Terraform creates the scope and ACL only - it never sees the PAT value, so the
# PAT is NOT in Terraform state.
# ---------------------------------------------------------------------------

resource "databricks_secret_scope" "newapi_ci" {
  name = "${var.prefix}newapi-ci"
}

# CI service principal: WRITE = put the PAT (and READ it from the notebook it runs).
resource "databricks_secret_acl" "newapi_ci_sp" {
  scope      = databricks_secret_scope.newapi_ci.name
  principal  = databricks_service_principal.ci.application_id
  permission = "WRITE"
}

# Folder CI deploys the notebook/config/schemas into on every run.
resource "databricks_directory" "newapi_ci" {
  path             = "/Shared/${var.prefix}newapi-ci"
  delete_recursive = true # CI writes files here that Terraform doesn't track
}

resource "databricks_permissions" "newapi_ci_dir" {
  directory_path = databricks_directory.newapi_ci.path

  access_control {
    service_principal_name = databricks_service_principal.ci.application_id
    permission_level       = "CAN_MANAGE"
  }
}

variable "newapi_base_url" {
  description = "Base URL of the new API (not secret). Endpoint paths live in newapi/config/endpoints.json."
  type        = string
  default     = "https://api.github.com"
}

resource "github_actions_environment_variable" "newapi" {
  for_each = {
    NEWAPI_BASE_URL          = var.newapi_base_url
    DBX_NEWAPI_SCOPE         = databricks_secret_scope.newapi_ci.name
    DBX_NEWAPI_WORKSPACE_DIR = databricks_directory.newapi_ci.path
  }
  repository    = var.github_repo
  environment   = github_repository_environment.dev.environment
  variable_name = each.key
  value         = each.value
}
