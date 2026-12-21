# ---------------------------------------------------------------------------
# OneStream prototype - admin side (applied locally, like the client's platform team)
#
# Mirrors the client:
#   1. An IaC pipeline (GitHub Actions + Terraform in iac/onestream/) creates the
#      Secrets Manager secret using a GitHub "deployment" role (OIDC).
#   2. An admin puts the PAT into the secret by hand (never in Git or state).
#   3. A notebook on an INTERACTIVE cluster reads it with boto3.
#
# Client:  interactive cluster + IAM instance profile -> boto3 default chain
# Sandbox: interactive cluster + UC SERVICE CREDENTIAL -> boto3 (no instance
#          profiles possible: this workspace's compute isn't in our AWS account)
# ---------------------------------------------------------------------------

variable "iac_environment" {
  description = "GitHub environment for the IaC pipeline (the deployment role trusts only this)."
  type        = string
  default     = "infra"
}

variable "interactive_policy_id" {
  description = "Interactive cluster policy for the test (workspace 'Personal Compute')."
  type        = string
  default     = "0016DEDA24C957BA"
}

variable "secrets_kms_key_arn" {
  description = "Customer-managed KMS key encrypting the secrets. null = AWS-managed aws/secretsmanager key (no kms grant needed)."
  type        = string
  default     = null
}

locals {
  onestream_secret_name   = "${var.prefix}onestream/api"
  onestream_secret_prefix = "${var.prefix}onestream/"
  account_id              = data.aws_caller_identity.current.account_id

  tf_state_bucket = "${var.prefix}tfstate-${local.account_id}-${var.aws_region}"
  iac_state_key   = "sandbox-ci/onestream.tfstate"

  iac_oidc_subject = replace(local.oidc_subject, ":environment:${var.github_environment}", ":environment:${var.iac_environment}")

  onestream_reader_role_name = "${var.prefix}dbx-onestream-reader"
  onestream_reader_role_arn  = "arn:aws:iam::${local.account_id}:role/${local.onestream_reader_role_name}"
}

data "aws_caller_identity" "current" {}

# ---------------------------------------------------------------------------
# 1) GitHub "deployment" role for the IaC pipeline
# ---------------------------------------------------------------------------
data "aws_iam_policy_document" "iac_trust" {
  statement {
    sid     = "GitHubOIDCInfraEnvironmentOnly"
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
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:sub"
      values   = [local.iac_oidc_subject]
    }
  }
}

resource "aws_iam_role" "iac" {
  name                 = "${var.prefix}gha-iac-deploy"
  description          = "Assumed by GitHub Actions (${local.iac_oidc_subject}) to manage OneStream secrets via Terraform"
  assume_role_policy   = data.aws_iam_policy_document.iac_trust.json
  max_session_duration = 3600
}

data "aws_iam_policy_document" "iac" {
  # Manage secrets under the prefix only. Note TagResource/UntagResource: CreateSecret
  # with tags (incl. provider default_tags) is ALSO authorised as TagResource - this
  # is the permission the client pipeline was missing.
  # Deliberately NO GetSecretValue/PutSecretValue: the pipeline can't read or write the PAT.
  statement {
    sid = "ManageOneStreamSecretsMetadata"
    actions = [
      "secretsmanager:CreateSecret",
      "secretsmanager:DescribeSecret",
      "secretsmanager:GetResourcePolicy",
      "secretsmanager:UpdateSecret",
      "secretsmanager:DeleteSecret",
      "secretsmanager:TagResource",
      "secretsmanager:UntagResource",
    ]
    resources = ["arn:aws:secretsmanager:${var.aws_region}:${local.account_id}:secret:${local.onestream_secret_prefix}*"]
  }

  # Terraform remote state for THIS stack only (object + native lock file).
  statement {
    sid       = "StateObject"
    actions   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
    resources = ["arn:aws:s3:::${local.tf_state_bucket}/${local.iac_state_key}", "arn:aws:s3:::${local.tf_state_bucket}/${local.iac_state_key}.tflock"]
  }
  statement {
    sid       = "StateList"
    actions   = ["s3:ListBucket"]
    resources = ["arn:aws:s3:::${local.tf_state_bucket}"]
    condition {
      test     = "StringLike"
      variable = "s3:prefix"
      values   = ["${local.iac_state_key}*", "env:/*"]
    }
  }
}

resource "aws_iam_role_policy" "iac" {
  name   = "${var.prefix}iac-onestream-secrets"
  role   = aws_iam_role.iac.id
  policy = data.aws_iam_policy_document.iac.json
}

# GitHub environment for the pipeline: branch "test" only.
resource "github_repository_environment" "infra" {
  repository  = var.github_repo
  environment = var.iac_environment
  deployment_branch_policy {
    protected_branches     = false
    custom_branch_policies = true
  }
}

resource "github_repository_environment_deployment_policy" "infra" {
  repository     = var.github_repo
  environment    = github_repository_environment.infra.environment
  branch_pattern = "test"
}

resource "github_actions_environment_secret" "iac_role" {
  repository  = var.github_repo
  environment = github_repository_environment.infra.environment
  secret_name = "AWS_ROLE_ARN"
  value       = aws_iam_role.iac.arn
}

resource "github_actions_environment_variable" "iac" {
  for_each = {
    AWS_REGION            = var.aws_region
    TF_STATE_BUCKET       = local.tf_state_bucket
    TF_STATE_KEY          = local.iac_state_key
    ONESTREAM_SECRET_NAME = local.onestream_secret_name
  }
  repository    = var.github_repo
  environment   = github_repository_environment.infra.environment
  variable_name = each.key
  value         = each.value
}

# ---------------------------------------------------------------------------
# 2) Databricks -> AWS: service credential (stand-in for the instance profile)
#    The role can read ONLY the OneStream secret. It references the secret by ARN
#    pattern, so it doesn't depend on the pipeline having run yet.
# ---------------------------------------------------------------------------
resource "databricks_credential" "onestream_reader" {
  name            = "${var.prefix}onestream-reader"
  purpose         = "SERVICE"
  comment         = "Interactive test: read ${local.onestream_secret_name} from AWS Secrets Manager"
  skip_validation = true # role is created below, after the external ID exists

  aws_iam_role {
    role_arn = local.onestream_reader_role_arn
  }
}

data "databricks_aws_unity_catalog_assume_role_policy" "onestream_reader" {
  aws_account_id = local.account_id
  role_name      = local.onestream_reader_role_name
  external_id    = databricks_credential.onestream_reader.aws_iam_role[0].external_id
}

resource "aws_iam_role" "onestream_reader" {
  name                 = local.onestream_reader_role_name
  description          = "Assumed via Databricks service credential ${databricks_credential.onestream_reader.name}; reads one secret"
  assume_role_policy   = data.databricks_aws_unity_catalog_assume_role_policy.onestream_reader.json
  max_session_duration = 3600
}

data "aws_iam_policy_document" "onestream_reader" {
  # Pattern-scoped: any secret under the prefix is readable, so a new data source
  # (e.g. sandbox-onestream/<next_api>) needs no IAM change - only a new secret.
  statement {
    sid       = "ReadSecretsUnderPrefix"
    actions   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
    resources = ["arn:aws:secretsmanager:${var.aws_region}:${local.account_id}:secret:${local.onestream_secret_prefix}*"]
  }

  # Only needed when secrets use a customer-managed KMS key (the client's case).
  # Limited to decrypts made BY Secrets Manager, for secrets under the same prefix.
  dynamic "statement" {
    for_each = var.secrets_kms_key_arn == null ? [] : [var.secrets_kms_key_arn]
    content {
      sid       = "DecryptViaSecretsManagerOnly"
      actions   = ["kms:Decrypt"]
      resources = [statement.value]
      condition {
        test     = "StringEquals"
        variable = "kms:ViaService"
        values   = ["secretsmanager.${var.aws_region}.amazonaws.com"]
      }
      condition {
        test     = "StringLike"
        variable = "kms:EncryptionContext:SecretARN"
        values   = ["arn:aws:secretsmanager:${var.aws_region}:${local.account_id}:secret:${local.onestream_secret_prefix}*"]
      }
    }
  }
}

resource "aws_iam_role_policy" "onestream_reader" {
  name   = "${var.prefix}read-onestream-secret"
  role   = aws_iam_role.onestream_reader.id
  policy = data.aws_iam_policy_document.onestream_reader.json
}

# Only you may use the credential (you run the notebook interactively).
resource "databricks_grants" "onestream_reader" {
  credential = databricks_credential.onestream_reader.id
  grant {
    principal  = data.databricks_current_user.me.user_name
    privileges = ["ACCESS"]
  }
}

output "onestream" {
  value = {
    secret_name        = local.onestream_secret_name
    iac_role_arn       = aws_iam_role.iac.arn
    service_credential = databricks_credential.onestream_reader.name
    interactive_policy = var.interactive_policy_id
  }
}
