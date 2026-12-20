# Bootstrap: the S3 bucket that holds the remote state for infra/.
# Apply this ONCE, first. Its own state stays local (bootstrap/terraform.tfstate,
# gitignored) because it contains nothing secret - just the bucket definition.
#
# Locking uses S3 native lock files (use_lockfile, Terraform >= 1.10), so no
# DynamoDB table is needed: cost is a few cents of S3 storage/requests.

terraform {
  required_version = ">= 1.11.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

provider "aws" {
  region  = var.aws_region
  profile = var.aws_profile

  default_tags {
    tags = local.tags
  }
}

data "aws_caller_identity" "current" {}

locals {
  bucket_name = "${var.prefix}tfstate-${data.aws_caller_identity.current.account_id}-${var.aws_region}"
  tags = merge({
    Project   = "${var.prefix}ci"
    ManagedBy = "terraform"
    Stack     = "bootstrap"
    Purpose   = "personal-sandbox"
  }, var.extra_tags)
}

resource "aws_s3_bucket" "state" {
  bucket = local.bucket_name

  # Sandbox convenience: lets `terraform destroy` delete the bucket even though
  # it still holds old state versions. Set to false if you want a safety net.
  force_destroy = var.force_destroy
}

resource "aws_s3_bucket_ownership_controls" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_public_access_block" "state" {
  bucket                  = aws_s3_bucket.state.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id
  versioning_configuration {
    status = "Enabled"
  }
}

# SSE-S3 (AES256) is free. Switch to "aws:kms" with a customer-managed key if
# you want KMS-level access control / audit (costs ~$1/month per key).
resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# Keep old state versions for 30 days only, so storage stays near zero.
resource "aws_s3_bucket_lifecycle_configuration" "state" {
  bucket = aws_s3_bucket.state.id

  rule {
    id     = "expire-noncurrent-state"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days = 30
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }

  depends_on = [aws_s3_bucket_versioning.state]
}

# Deny any non-TLS access to the state bucket.
data "aws_iam_policy_document" "state" {
  statement {
    sid     = "DenyInsecureTransport"
    effect  = "Deny"
    actions = ["s3:*"]
    resources = [
      aws_s3_bucket.state.arn,
      "${aws_s3_bucket.state.arn}/*",
    ]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "state" {
  bucket     = aws_s3_bucket.state.id
  policy     = data.aws_iam_policy_document.state.json
  depends_on = [aws_s3_bucket_public_access_block.state]
}
