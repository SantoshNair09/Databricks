locals {
  tags = merge({
    Project   = "${var.prefix}ci"
    ManagedBy = "terraform"
    Stack     = "infra"
    Purpose   = "personal-sandbox"
  }, var.extra_tags)

  oidc_host = "token.actions.githubusercontent.com"

  # GitHub OIDC "sub" claim. Repos using GitHub's immutable subject format
  # (check: gh api repos/<owner>/<repo>/actions/oidc/customization/sub) send
  #   repo:<owner>@<owner_id>/<repo>@<repo_id>:environment:<env>
  # which also defeats repo-rename/recreate hijacking. Legacy format:
  #   repo:<owner>/<repo>:environment:<env>
  oidc_subject = (var.github_oidc_immutable_subject
    ? "repo:${var.github_owner}@${data.github_user.owner.id}/${var.github_repo}@${data.github_repository.this.repo_id}:environment:${var.github_environment}"
    : "repo:${var.github_owner}/${var.github_repo}:environment:${var.github_environment}"
  )
}

data "github_user" "owner" {
  username = var.github_owner
}

data "github_repository" "this" {
  full_name = "${var.github_owner}/${var.github_repo}"
}

# ---------------------------------------------------------------------------
# GitHub OIDC provider
# ---------------------------------------------------------------------------
resource "aws_iam_openid_connect_provider" "github" {
  count          = var.create_oidc_provider ? 1 : 0
  url            = "https://${local.oidc_host}"
  client_id_list = ["sts.amazonaws.com"]
  # thumbprint_list is optional: AWS validates GitHub's cert via its trusted CA store.
}

data "aws_iam_openid_connect_provider" "github" {
  count = var.create_oidc_provider ? 0 : 1
  url   = "https://${local.oidc_host}"
}

locals {
  oidc_provider_arn = var.create_oidc_provider ? aws_iam_openid_connect_provider.github[0].arn : data.aws_iam_openid_connect_provider.github[0].arn
}

# ---------------------------------------------------------------------------
# Role assumable ONLY by jobs in repo:<owner>/<repo>:environment:dev
# ---------------------------------------------------------------------------
data "aws_iam_policy_document" "gha_trust" {
  statement {
    sid     = "GitHubOIDCDevEnvironmentOnly"
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [local.oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:aud"
      values   = ["sts.amazonaws.com"]
    }

    # Exact match (StringEquals, not StringLike): no wildcards, no other
    # branches/PRs/environments, no other repos.
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:sub"
      values   = [local.oidc_subject]
    }
  }
}

resource "aws_iam_role" "gha" {
  name                 = "${var.prefix}gha-ci"
  description          = "Assumed by GitHub Actions (${local.oidc_subject}) to read CI secrets"
  assume_role_policy   = data.aws_iam_policy_document.gha_trust.json
  max_session_duration = 3600
}

# ---------------------------------------------------------------------------
# Secrets Manager
# recovery_window_in_days = 0 -> deleted immediately on destroy, so the names
# can be reused right away (sandbox teardown). Cost: $0.40/secret/month, prorated.
# Encrypted with the AWS-managed key aws/secretsmanager (no extra KMS cost and
# no kms:Decrypt grant needed for same-account callers).
# ---------------------------------------------------------------------------
resource "aws_secretsmanager_secret" "oldapi" {
  name                    = "${var.prefix}oldapi/ci"
  description             = "Old API (Basic auth): {api_url, username, password}. Value managed via AWS CLI."
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret" "newapi" {
  name                    = "${var.prefix}newapi/ci"
  description             = "New API (Bearer PAT): {api_url, pat}. Value managed via AWS CLI."
  recovery_window_in_days = 0
}

resource "aws_secretsmanager_secret" "databricks" {
  name                    = "${var.prefix}databricks/ci"
  description             = "Databricks CI service principal OAuth M2M: {client_id, client_secret}. Managed by Terraform."
  recovery_window_in_days = 0
}

# Placeholder first versions for old/new API. Only these placeholders ever reach
# Terraform state: the provider reads back THIS version id, not AWSCURRENT, and
# ignore_changes stops Terraform from fighting values you set with the AWS CLI.
resource "aws_secretsmanager_secret_version" "oldapi_seed" {
  secret_id = aws_secretsmanager_secret.oldapi.id
  secret_string = jsonencode({
    api_url  = var.old_api_placeholder_url
    username = "CHANGE_ME"
    password = "CHANGE_ME"
  })

  lifecycle {
    ignore_changes = [secret_string, version_stages]
  }
}

resource "aws_secretsmanager_secret_version" "newapi_seed" {
  secret_id = aws_secretsmanager_secret.newapi.id
  secret_string = jsonencode({
    api_url = var.new_api_placeholder_url
    pat     = "CHANGE_ME"
  })

  lifecycle {
    ignore_changes = [secret_string, version_stages]
  }
}

# The Databricks SP secret IS stored in Terraform state (here and in
# databricks_service_principal_secret) - unavoidable when Terraform creates it.
resource "aws_secretsmanager_secret_version" "databricks" {
  secret_id = aws_secretsmanager_secret.databricks.id
  secret_string = jsonencode({
    client_id     = databricks_service_principal.ci.application_id
    client_secret = databricks_service_principal_secret.ci.secret
  })
}

# ---------------------------------------------------------------------------
# Least privilege: GetSecretValue on exactly these three secret ARNs.
# ---------------------------------------------------------------------------
data "aws_iam_policy_document" "gha_secrets" {
  statement {
    sid     = "ReadCiSecretsOnly"
    effect  = "Allow"
    actions = ["secretsmanager:GetSecretValue"]
    resources = [
      aws_secretsmanager_secret.oldapi.arn,
      aws_secretsmanager_secret.newapi.arn,
      aws_secretsmanager_secret.databricks.arn,
    ]
  }
}

resource "aws_iam_role_policy" "gha_secrets" {
  name   = "${var.prefix}read-ci-secrets"
  role   = aws_iam_role.gha.id
  policy = data.aws_iam_policy_document.gha_secrets.json
}
