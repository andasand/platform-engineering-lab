output "instance_id" {
  value       = aws_instance.lab.id
  description = "SSM target. There is intentionally no public application URL."
}

output "ami_id" {
  value       = aws_instance.lab.ami
  description = "Resolved AL2023 AMI; pin this in terraform.tfvars before approving future plans."
}

output "region" {
  value = var.aws_region
}

output "ssm_session_command" {
  value = "aws ssm start-session${var.aws_profile == null ? "" : " --profile ${var.aws_profile}"} --region ${var.aws_region} --target ${aws_instance.lab.id}"
}

output "grafana_forward_command" {
  value = "aws ssm start-session${var.aws_profile == null ? "" : " --profile ${var.aws_profile}"} --region ${var.aws_region} --target ${aws_instance.lab.id} --document-name AWS-StartPortForwardingSession --parameters '{\"portNumber\":[\"3000\"],\"localPortNumber\":[\"13000\"]}'"
}

output "budget_enabled" {
  value = var.budget_email != ""
}

output "elasticsearch_instance_id" {
  value       = try(aws_instance.elasticsearch[0].id, null)
  description = "Dedicated Elasticsearch EC2 instance and SSM target."
}

output "elasticsearch_private_endpoint" {
  value       = "https://${var.elasticsearch_private_ip}:443"
  description = "Reserved private TLS endpoint intended for the optional Elasticsearch host. Elasticsearch is not deployed yet."
}

output "elasticsearch_ssm_session_command" {
  value       = try("aws ssm start-session${var.aws_profile == null ? "" : " --profile ${var.aws_profile}"} --region ${var.aws_region} --target ${aws_instance.elasticsearch[0].id}", null)
  description = "SSM-only administrative access command for the dedicated Elasticsearch host."
}

output "lab_lifecycle_document_name" {
  value       = aws_ssm_document.lab_lifecycle.name
  description = "SSM Command document used for idempotent service health and graceful shutdown operations."
}

output "lab_scheduler_group_name" {
  value       = aws_scheduler_schedule_group.lab_lifecycle.name
  description = "EventBridge Scheduler group for independent one-time lab shutdown safeguards."
}

output "lab_scheduler_role_arn" {
  value       = aws_iam_role.lab_scheduler.arn
  description = "Scoped execution role used only by the lab lifecycle schedule group."
}

output "data_lake_bucket_name" {
  value       = aws_s3_bucket.data_lake.bucket
  description = "Private S3 bucket for raw, processed, failed, and curated data zones."
}

output "data_lake_region" {
  value       = var.aws_region
  description = "AWS Region containing the data lake bucket and S3 gateway endpoint."
}

output "data_lake_s3_gateway_endpoint_id" {
  value       = aws_vpc_endpoint.s3.id
  description = "S3 Gateway VPC Endpoint attached to the application subnet route table."
}

output "data_lake_object_key_pattern" {
  value       = "zone/service/year=YYYY/month=MM/day=DD/batch-id"
  description = "Required object-key layout; zone is raw, processed, failed, or curated."
}
