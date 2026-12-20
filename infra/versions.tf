terraform {
  required_version = ">= 1.11.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    databricks = {
      source  = "databricks/databricks"
      version = "~> 1.80"
    }
    github = {
      source  = "integrations/github"
      version = "~> 6.0"
    }
  }

  # Partial config: bucket/key/region come from backend.hcl (gitignored),
  # generated from the bootstrap output. See README "Step 2".
  backend "s3" {}
}

# All three providers use your LOCAL CLI logins. Nothing is hard-coded:
#  - AWS:        the named profile from ~/.aws (var.aws_profile)
#  - Databricks: the named profile from ~/.databrickscfg (var.databricks_profile)
#  - GitHub:     the GITHUB_TOKEN env var -> export GITHUB_TOKEN="$(gh auth token)"

provider "aws" {
  region  = var.aws_region
  profile = var.aws_profile

  default_tags {
    tags = local.tags
  }
}

provider "databricks" {
  host    = var.databricks_host
  profile = var.databricks_profile
}

provider "github" {
  owner = var.github_owner
}
