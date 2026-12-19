output "results_bucket" {
  description = "측정 결과를 올릴 S3 버킷"
  value       = aws_s3_bucket.results.bucket
}

output "ecr_registry" {
  description = "ECR 레지스트리 주소"
  value       = "${local.account_id}.dkr.ecr.${var.region}.amazonaws.com"
}

output "ecr_repositories" {
  description = "서비스별 ECR 저장소 URL"
  value       = { for k, r in aws_ecr_repository.app : k => r.repository_url }
}
