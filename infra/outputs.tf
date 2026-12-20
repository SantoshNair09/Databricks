output "gha_role_arn" {
  value = aws_iam_role.gha.arn
}

output "oidc_subject" {
  value = local.oidc_subject
}

output "secret_names" {
  value = {
    oldapi     = aws_secretsmanager_secret.oldapi.name
    newapi     = aws_secretsmanager_secret.newapi.name
    databricks = aws_secretsmanager_secret.databricks.name
  }
}

output "databricks_job_id" {
  value = databricks_job.hello.id
}

output "databricks_job_url" {
  value = "${trimsuffix(var.databricks_host, "/")}/jobs/${databricks_job.hello.id}"
}

output "databricks_sp_application_id" {
  description = "The SP's client_id (not secret on its own)."
  value       = databricks_service_principal.ci.application_id
}
