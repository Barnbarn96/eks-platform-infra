output "state_bucket_name" {
  description = "Put this in envs/lab/backend.tf"
  value       = aws_s3_bucket.tfstate.bucket
}

output "account_id" {
  value = data.aws_caller_identity.current.account_id
}

output "ecr_registry" {
  description = "Registry host for docker login and image references"
  value       = "${data.aws_caller_identity.current.account_id}.dkr.ecr.${var.region}.amazonaws.com"
}

output "ecr_repository_urls" {
  value = { for name, repo in aws_ecr_repository.app : name => repo.repository_url }
}
