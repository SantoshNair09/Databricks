# OneStream secret - created by the IaC pipeline (.github/workflows/iac-onestream.yml)
# using the GitHub deployment role. Only the secret's metadata lives here: NO value,
# NO secret_version. An admin puts the PAT in afterwards (scripts/set-newapi-pat.sh
# with SECRET_ID=<name>). Nothing sensitive ends up in this stack's state.

terraform {
  required_version = ">= 1.10"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
  backend "s3" {} # bucket/key/region passed with -backend-config by the workflow
}

variable "aws_region" {
  type = string
}

variable "secret_name" {
  description = "e.g. sandbox-onestream/api (the deployment role may only manage sandbox-onestream/*)"
  type        = string
}

provider "aws" {
  region = var.aws_region
  # default_tags are sent with CreateSecret -> needs secretsmanager:TagResource
  default_tags {
    tags = {
      Project   = "sandbox-ci"
      ManagedBy = "terraform-iac-pipeline"
      Purpose   = "personal-sandbox"
    }
  }
}

resource "aws_secretsmanager_secret" "onestream" {
  name                    = var.secret_name
  description             = "OneStream API credentials: {api_url, pat} now, {api_url, username, password} later. Value set by an admin, not Terraform."
  recovery_window_in_days = 0 # sandbox: immediate delete on destroy

  tags = {
    System = "onestream"
  }
}

output "secret_name" {
  value = aws_secretsmanager_secret.onestream.name
}
