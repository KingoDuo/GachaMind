output "url" {
  value = "https://${var.domain}"
}

output "alb_dns_name" {
  description = "edge_enabled=false 면 null"
  value       = one(aws_lb.main[*].dns_name)
}

output "ecr_repositories" {
  value = { for k, r in aws_ecr_repository.app : k => r.repository_url }
}

output "core_asg_name" {
  description = "core ASG(1대). 인스턴스 접속은 aws ssm start-session --target <id>"
  value       = aws_autoscaling_group.core.name
}

output "nat_instance_ids" {
  value = aws_instance.nat[*].id
}

output "pg_backup_bucket" {
  value = aws_s3_bucket.pg_backup.bucket
}

output "app_asg_name" {
  description = "app 인스턴스 ASG. desired 조정은 infra/env.sh"
  value       = aws_autoscaling_group.app.name
}
