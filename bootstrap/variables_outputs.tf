variable "aws_region" {
  description = "AWS region for the state bucket."
  type        = string
}

variable "aws_profile" {
  description = "Local AWS CLI profile to use (credentials never go in code)."
  type        = string
  default     = "default"
}

variable "prefix" {
  description = "Name prefix for every resource, e.g. \"sandbox-\"."
  type        = string
  default     = "sandbox-"
}

variable "force_destroy" {
  description = "Allow destroying the bucket even if it still contains state versions."
  type        = bool
  default     = true
}

variable "extra_tags" {
  description = "Additional tags for all resources."
  type        = map(string)
  default     = {}
}

output "state_bucket" {
  value = aws_s3_bucket.state.id
}

output "backend_hcl" {
  description = "Paste into infra/backend.hcl (or run the command in the README)."
  value       = <<-EOT
    bucket       = "${aws_s3_bucket.state.id}"
    key          = "${var.prefix}ci/infra.tfstate"
    region       = "${var.aws_region}"
    profile      = "${var.aws_profile}"
    encrypt      = true
    use_lockfile = true
  EOT
}
