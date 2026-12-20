# GitHub environment "dev", restricted to the allowed branches.
# NOTE: environment secrets on a PRIVATE repo need GitHub Pro/Team/Enterprise.

resource "github_repository_environment" "dev" {
  repository  = var.github_repo
  environment = var.github_environment

  deployment_branch_policy {
    protected_branches     = false
    custom_branch_policies = true
  }
}

resource "github_repository_environment_deployment_policy" "branches" {
  for_each       = toset(var.allowed_branches)
  repository     = var.github_repo
  environment    = github_repository_environment.dev.environment
  branch_pattern = each.value
}

# These are identifiers, not credentials: the role ARN and secret NAMES.
# (Their values do appear in Terraform state - harmless.)
locals {
  gh_env_secrets = {
    AWS_ROLE_ARN        = aws_iam_role.gha.arn
    OLD_API_SECRET_NAME = aws_secretsmanager_secret.oldapi.name
    NEW_API_SECRET_NAME = aws_secretsmanager_secret.newapi.name
    DBX_SECRET_NAME     = aws_secretsmanager_secret.databricks.name
  }

  gh_env_vars = {
    AWS_REGION        = var.aws_region
    DATABRICKS_HOST   = var.databricks_host
    DATABRICKS_JOB_ID = databricks_job.hello.id
  }
}

resource "github_actions_environment_secret" "this" {
  for_each    = local.gh_env_secrets
  repository  = var.github_repo
  environment = github_repository_environment.dev.environment
  secret_name = each.key
  value       = each.value
}

resource "github_actions_environment_variable" "this" {
  for_each      = local.gh_env_vars
  repository    = var.github_repo
  environment   = github_repository_environment.dev.environment
  variable_name = each.key
  value         = each.value
}
