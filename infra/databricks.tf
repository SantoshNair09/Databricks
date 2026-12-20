# ---------------------------------------------------------------------------
# Service principal + OAuth M2M secret
# Workspace-level provider: recent provider versions create SP OAuth secrets
# through the workspace API on AWS, so no account-level provider / account ID
# is needed (you must be a workspace admin). If apply fails with a
# "not supported at workspace level" error, see README -> Troubleshooting.
# ---------------------------------------------------------------------------
resource "databricks_service_principal" "ci" {
  display_name     = "${var.prefix}ci-sp"
  workspace_access = true # needed to call workspace APIs (current-user me, jobs)
  # No cluster-create, SQL or admin entitlements.
}

resource "databricks_service_principal_secret" "ci" {
  service_principal_id = databricks_service_principal.ci.id
}

# Using the SP as a job's run_as requires the job creator (you, running
# Terraform) to hold "Service Principal: User" on it - workspace admin is not
# enough. This rule set is AUTHORITATIVE for the SP's roles, so it also keeps
# you as Manager.
data "databricks_current_user" "me" {}

resource "databricks_access_control_rule_set" "ci_sp" {
  name = "accounts/${var.databricks_account_id}/servicePrincipals/${databricks_service_principal.ci.application_id}/ruleSets/default"

  grant_rules {
    principals = [data.databricks_current_user.me.acl_principal_id]
    role       = "roles/servicePrincipal.manager"
  }

  grant_rules {
    principals = [data.databricks_current_user.me.acl_principal_id]
    role       = "roles/servicePrincipal.user"
  }
}

# ---------------------------------------------------------------------------
# Tiny job: one notebook on serverless compute (no cluster block = serverless).
# Runs as the SP, so "current user" in the output is the SP.
# ---------------------------------------------------------------------------
resource "databricks_directory" "ci" {
  path = "/Shared/${var.prefix}ci"
}

resource "databricks_notebook" "hello" {
  path     = "${databricks_directory.ci.path}/hello_job"
  language = "PYTHON"
  source   = "${path.module}/../notebooks/hello_job.py"
}

# SP can read (not edit) the notebook folder it runs.
resource "databricks_permissions" "ci_dir" {
  directory_path = databricks_directory.ci.path

  access_control {
    service_principal_name = databricks_service_principal.ci.application_id
    permission_level       = "CAN_READ"
  }
}

resource "databricks_job" "hello" {
  name                = "${var.prefix}ci-hello"
  description         = "Sandbox CI smoke test: prints hello and the current user."
  max_concurrent_runs = 1
  timeout_seconds     = 1200
  tags                = local.tags

  task {
    task_key = "hello"
    notebook_task {
      notebook_path = databricks_notebook.hello.path
    }
    # No new_cluster / existing_cluster_id -> serverless jobs compute.
  }

  run_as {
    service_principal_name = databricks_service_principal.ci.application_id
  }

  depends_on = [databricks_access_control_rule_set.ci_sp]
}

# SP may trigger and view runs; it cannot edit or delete the job.
resource "databricks_permissions" "job" {
  job_id = databricks_job.hello.id

  access_control {
    service_principal_name = databricks_service_principal.ci.application_id
    permission_level       = "CAN_MANAGE_RUN"
  }
}
