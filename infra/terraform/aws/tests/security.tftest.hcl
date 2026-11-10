mock_provider "aws" {}
mock_provider "aws" {
  alias = "billing"
}

run "secure_defaults" {
  command = plan
  variables {
    ami_id                        = "ami-0123456789abcdef0"
    elasticsearch_ami_id          = "ami-0fedcba9876543210"
    enable_elasticsearch_instance = true
    budget_email                  = ""
  }
  override_data {
    target = data.aws_availability_zones.available
    values = { names = ["us-east-2a"] }
  }
  override_data {
    target          = data.aws_caller_identity.current
    override_during = plan
    values          = { account_id = "598387452073" }
  }
  override_resource {
    target          = aws_instance.lab
    override_during = plan
    values = {
      id  = "i-application"
      arn = "arn:aws:ec2:us-east-2:598387452073:instance/i-application"
    }
  }
  override_resource {
    target          = aws_subnet.public
    override_during = plan
    values          = { id = "subnet-existing" }
  }
  override_resource {
    target          = aws_route_table.public
    override_during = plan
    values          = { id = "rtb-existing" }
  }
  override_resource {
    target          = aws_security_group.lab
    override_during = plan
    values          = { id = "sg-application" }
  }
  override_resource {
    target          = aws_ebs_volume.elasticsearch_data
    override_during = plan
    values          = { id = "vol-elasticsearch" }
  }
  override_resource {
    target          = aws_instance.elasticsearch[0]
    override_during = plan
    values = {
      id  = "i-elasticsearch"
      arn = "arn:aws:ec2:us-east-2:598387452073:instance/i-elasticsearch"
    }
  }
  override_resource {
    target          = aws_ssm_document.lab_lifecycle
    override_during = plan
    values          = { arn = "arn:aws:ssm:us-east-2:598387452073:document/platform-engineering-lab-lifecycle" }
  }
  override_resource {
    target          = aws_scheduler_schedule_group.lab_lifecycle
    override_during = plan
    values          = { arn = "arn:aws:scheduler:us-east-2:598387452073:schedule-group/platform-engineering-lab-lifecycle" }
  }
  override_resource {
    target          = aws_s3_bucket.data_lake
    override_during = plan
    values = {
      id     = "platform-engineering-lab-data-598387452073-us-east-2"
      bucket = "platform-engineering-lab-data-598387452073-us-east-2"
      arn    = "arn:aws:s3:::platform-engineering-lab-data-598387452073-us-east-2"
    }
  }
  assert {
    condition     = length(aws_security_group.lab.ingress) == 0
    error_message = "The instance must have no inbound security-group rules."
  }
  assert {
    condition     = aws_instance.lab.root_block_device[0].encrypted && aws_instance.lab.root_block_device[0].volume_type == "gp3"
    error_message = "Root storage must be encrypted gp3."
  }
  assert {
    condition     = aws_instance.lab.metadata_options[0].http_tokens == "required" && aws_instance.lab.metadata_options[0].http_put_response_hop_limit == 1
    error_message = "Require IMDSv2 and prevent container access to instance credentials."
  }
  assert {
    condition     = aws_instance.lab.credit_specification[0].cpu_credits == "standard"
    error_message = "Do not enable billable unlimited surplus CPU credits."
  }
  assert {
    condition     = aws_vpc_security_group_egress_rule.https.from_port == 443 && aws_vpc_security_group_egress_rule.https.to_port == 443
    error_message = "Internet egress must be restricted to HTTPS."
  }
  assert {
    condition     = length(aws_budgets_budget.monthly) == 0
    error_message = "No budget recipient means no budget resource."
  }
  assert {
    condition     = length(jsondecode(aws_iam_role_policy.session_manager.policy).Statement[0].Action) == 5
    error_message = "Instance IAM must remain limited to agent registration and SSM session channels."
  }
  assert {
    condition = (aws_s3_bucket.data_lake.bucket == "platform-engineering-lab-data-598387452073-us-east-2" &&
      !aws_s3_bucket.data_lake.force_destroy &&
      aws_s3_bucket_public_access_block.data_lake.block_public_acls &&
      aws_s3_bucket_public_access_block.data_lake.block_public_policy &&
      aws_s3_bucket_public_access_block.data_lake.ignore_public_acls &&
    aws_s3_bucket_public_access_block.data_lake.restrict_public_buckets)
    error_message = "The data lake must use its account-scoped name and block every form of public access."
  }
  assert {
    condition = (aws_s3_bucket_ownership_controls.data_lake.rule[0].object_ownership == "BucketOwnerEnforced" &&
      one([for rule in aws_s3_bucket_server_side_encryption_configuration.data_lake.rule :
        one([for encryption in rule.apply_server_side_encryption_by_default : encryption.sse_algorithm])
      ]) == "AES256" &&
    aws_s3_bucket_versioning.data_lake.versioning_configuration[0].status == "Enabled")
    error_message = "The data lake must disable ACLs, encrypt by default, and retain object versions."
  }
  assert {
    condition = (length(aws_s3_bucket_lifecycle_configuration.data_lake.rule) == 5 &&
      one([for rule in aws_s3_bucket_lifecycle_configuration.data_lake.rule : rule.expiration[0].days if rule.id == "raw-retention"]) == 30 &&
      one([for rule in aws_s3_bucket_lifecycle_configuration.data_lake.rule : rule.expiration[0].days if rule.id == "processed-retention"]) == 30 &&
      one([for rule in aws_s3_bucket_lifecycle_configuration.data_lake.rule : rule.expiration[0].days if rule.id == "failed-retention"]) == 14 &&
    one([for rule in aws_s3_bucket_lifecycle_configuration.data_lake.rule : rule.expiration[0].days if rule.id == "curated-retention"]) == 90)
    error_message = "Each logical data zone must use the reviewed current-object retention period."
  }
  assert {
    condition = (one([for statement in data.aws_iam_policy_document.data_lake_tls_only.statement : statement.effect]) == "Deny" &&
      contains(one([for statement in data.aws_iam_policy_document.data_lake_tls_only.statement : statement.actions]), "s3:*") &&
      one(flatten([for statement in data.aws_iam_policy_document.data_lake_tls_only.statement :
        [for condition in statement.condition : condition.variable]
    ])) == "aws:SecureTransport")
    error_message = "The bucket policy must explicitly deny non-TLS S3 requests."
  }
  assert {
    condition = (aws_vpc_endpoint.s3.vpc_endpoint_type == "Gateway" &&
      aws_vpc_endpoint.s3.service_name == "com.amazonaws.us-east-2.s3" &&
    aws_vpc_endpoint.s3.route_table_ids == toset([aws_route_table.public.id]))
    error_message = "S3 traffic must use a gateway endpoint attached to the existing application route table."
  }
  assert {
    condition = (contains(flatten([for statement in data.aws_iam_policy_document.application_data_lake.statement : statement.actions]), "s3:GetObject") &&
      contains(flatten([for statement in data.aws_iam_policy_document.application_data_lake.statement : statement.actions]), "s3:PutObject") &&
      contains(flatten([for statement in data.aws_iam_policy_document.application_data_lake.statement : statement.actions]), "s3:ListBucket") &&
    !contains(flatten([for statement in data.aws_iam_policy_document.application_data_lake.statement : statement.actions]), "s3:DeleteObject"))
    error_message = "Application S3 permissions must be limited to the named bucket and must not allow object deletion."
  }
  assert {
    condition = (aws_instance.elasticsearch[0].instance_type == "t3.medium" &&
      aws_instance.elasticsearch[0].availability_zone == "us-east-2a" &&
    aws_instance.elasticsearch[0].subnet_id == aws_subnet.public.id)
    error_message = "Elasticsearch must use t3.medium in the existing us-east-2a subnet."
  }
  assert {
    condition = (aws_vpc_security_group_ingress_rule.elasticsearch_https_from_application.from_port == 443 &&
      aws_vpc_security_group_ingress_rule.elasticsearch_https_from_application.to_port == 443 &&
      aws_vpc_security_group_ingress_rule.elasticsearch_https_from_application.referenced_security_group_id == aws_security_group.lab.id &&
      aws_vpc_security_group_ingress_rule.elasticsearch_https_from_application.cidr_ipv4 == null &&
    aws_vpc_security_group_ingress_rule.elasticsearch_https_from_application.cidr_ipv6 == null)
    error_message = "Elasticsearch HTTPS ingress must reference only the existing application security group."
  }
  assert {
    condition = (aws_ebs_volume.elasticsearch_data.encrypted &&
      aws_ebs_volume.elasticsearch_data.type == "gp3" &&
      aws_ebs_volume.elasticsearch_data.size == 30 &&
    aws_ebs_volume.elasticsearch_data.availability_zone == "us-east-2a")
    error_message = "Elasticsearch data must use a separate encrypted 30 GiB gp3 volume in us-east-2a."
  }
  assert {
    condition = (aws_volume_attachment.elasticsearch_data[0].volume_id == aws_ebs_volume.elasticsearch_data.id &&
      aws_volume_attachment.elasticsearch_data[0].instance_id == aws_instance.elasticsearch[0].id &&
    !aws_volume_attachment.elasticsearch_data[0].force_detach)
    error_message = "The durable data volume must attach safely to the dedicated Elasticsearch instance."
  }
  assert {
    condition = (aws_instance.elasticsearch[0].metadata_options[0].http_tokens == "required" &&
      aws_instance.elasticsearch[0].metadata_options[0].http_put_response_hop_limit == 1 &&
    aws_instance.elasticsearch[0].credit_specification[0].cpu_credits == "standard")
    error_message = "Elasticsearch must use IMDSv2 and standard CPU credits."
  }
  assert {
    condition     = length(jsondecode(aws_iam_role_policy.elasticsearch_session_manager.policy).Statement[0].Action) == 5
    error_message = "Elasticsearch IAM must remain limited to SSM registration and session channels."
  }
  assert {
    condition = (strcontains(file("${path.module}/templates/elasticsearch-bootstrap.sh"), "no Elasticsearch container has been deployed") &&
      !strcontains(file("${path.module}/templates/elasticsearch-bootstrap.sh"), "docker compose up") &&
      !strcontains(file("${path.module}/templates/elasticsearch-bootstrap.sh"), "ELASTIC_PASSWORD") &&
      !strcontains(file("${path.module}/templates/elasticsearch-bootstrap.sh"), "mkfs") &&
    strcontains(file("${path.module}/templates/elasticsearch-bootstrap.sh"), "Automatic formatting is prohibited"))
    error_message = "Elasticsearch bootstrap must contain no container deployment, secrets, or automatic formatting."
  }
  assert {
    condition = (aws_scheduler_schedule_group.lab_lifecycle.name == "platform-engineering-lab-lifecycle" &&
      jsondecode(aws_iam_role.lab_scheduler.assume_role_policy).Statement[0].Principal.Service == "scheduler.amazonaws.com" &&
      jsondecode(aws_iam_role.lab_scheduler.assume_role_policy).Statement[0].Condition.StringEquals["aws:SourceAccount"] == "598387452073" &&
    jsondecode(aws_iam_role.lab_scheduler.assume_role_policy).Statement[0].Condition.StringEquals["aws:SourceArn"] == aws_scheduler_schedule_group.lab_lifecycle.arn)
    error_message = "Only the account's dedicated lab schedule group may assume the lifecycle role."
  }
  assert {
    condition = (jsondecode(aws_iam_role_policy.lab_scheduler.policy).Statement[0].Action == "ssm:SendCommand" &&
      jsondecode(aws_iam_role_policy.lab_scheduler.policy).Statement[1].Action == "ec2:StopInstances" &&
      !strcontains(aws_iam_role_policy.lab_scheduler.policy, "\"Resource\":\"*\"") &&
    length(jsondecode(aws_iam_role_policy.lab_scheduler.policy).Statement[1].Resource) == 2)
    error_message = "Scheduler permissions must be limited to graceful command and exact-instance stop operations."
  }
  assert {
    condition = (strcontains(aws_ssm_document.lab_lifecycle.content, "GracefulStop") &&
      strcontains(aws_ssm_document.lab_lifecycle.content, "stop --timeout 120 postgres") &&
      strcontains(aws_ssm_document.lab_lifecycle.content, "ELASTICSEARCH_STATUS=not-deployed") &&
      !strcontains(aws_ssm_document.lab_lifecycle.content, "{{") &&
      !strcontains(aws_ssm_document.lab_lifecycle.content, "down -v") &&
    !strcontains(aws_ssm_document.lab_lifecycle.content, "docker volume rm"))
    error_message = "The lifecycle document must avoid SSM double-brace parsing and gracefully stop PostgreSQL without removing persistent data."
  }
}

run "application_lifecycle_only" {
  command = plan
  variables {
    ami_id                        = "ami-0123456789abcdef0"
    elasticsearch_ami_id          = "ami-0fedcba9876543210"
    enable_elasticsearch_instance = false
    budget_email                  = ""
  }
  override_data {
    target = data.aws_availability_zones.available
    values = { names = ["us-east-2a"] }
  }
  override_data {
    target          = data.aws_caller_identity.current
    override_during = plan
    values          = { account_id = "598387452073" }
  }
  override_resource {
    target          = aws_instance.lab
    override_during = plan
    values = {
      id  = "i-application"
      arn = "arn:aws:ec2:us-east-2:598387452073:instance/i-application"
    }
  }
  override_resource {
    target          = aws_ssm_document.lab_lifecycle
    override_during = plan
    values          = { arn = "arn:aws:ssm:us-east-2:598387452073:document/platform-engineering-lab-lifecycle" }
  }
  assert {
    condition     = length(aws_instance.elasticsearch) == 0 && length(aws_volume_attachment.elasticsearch_data) == 0
    error_message = "The application lifecycle plan must not launch or attach an Elasticsearch host by default."
  }
  assert {
    condition     = length(jsondecode(aws_iam_role_policy.lab_scheduler.policy).Statement[1].Resource) == 1
    error_message = "The disabled Elasticsearch host must not appear in the Scheduler stop policy."
  }
}

run "optional_budget" {
  command = plan
  variables {
    ami_id               = "ami-0123456789abcdef0"
    elasticsearch_ami_id = "ami-0fedcba9876543210"
    budget_email         = "lab-owner@example.com"
  }
  override_data {
    target = data.aws_availability_zones.available
    values = { names = ["us-east-2a"] }
  }
  override_data {
    target          = data.aws_caller_identity.current
    override_during = plan
    values          = { account_id = "598387452073" }
  }
  assert {
    condition     = length(aws_budgets_budget.monthly) == 1 && length(aws_budgets_budget.monthly[0].notification) == 1
    error_message = "A configured recipient must receive exactly one actual-spend alert."
  }
  assert {
    condition     = aws_budgets_budget.monthly[0].limit_amount == "25" && !aws_budgets_budget.monthly[0].cost_types[0].include_credit
    error_message = "The budget must be $25 before promotional credits offset costs."
  }
  assert {
    condition = alltrue([for notification in aws_budgets_budget.monthly[0].notification :
      notification.notification_type == "ACTUAL" && notification.threshold == 100 &&
      notification.threshold_type == "PERCENTAGE" &&
      notification.subscriber_email_addresses == toset(["lab-owner@example.com"])
    ])
    error_message = "Alert must use 100% of actual spending and the configured email."
  }
}
