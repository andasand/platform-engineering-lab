data "aws_availability_zones" "available" {
  state = "available"
  filter {
    name   = "zone-type"
    values = ["availability-zone"]
  }
}

data "aws_ssm_parameter" "al2023" {
  count = var.ami_id == null ? 1 : 0
  name  = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

data "aws_ssm_parameter" "elasticsearch_al2023" {
  count = var.elasticsearch_ami_id == null ? 1 : 0
  name  = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

data "aws_caller_identity" "current" {}

resource "aws_vpc" "lab" {
  cidr_block           = "10.42.0.0/16"
  enable_dns_support   = true
  enable_dns_hostnames = true
  tags                 = { Name = var.project_name }
}

resource "aws_subnet" "public" {
  vpc_id                  = aws_vpc.lab.id
  cidr_block              = "10.42.1.0/24"
  availability_zone       = sort(data.aws_availability_zones.available.names)[0]
  map_public_ip_on_launch = false
  tags                    = { Name = "${var.project_name}-public" }
}

resource "aws_internet_gateway" "lab" {
  vpc_id = aws_vpc.lab.id
  tags   = { Name = var.project_name }
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.lab.id
  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = aws_internet_gateway.lab.id
  }
  tags = { Name = "${var.project_name}-public" }
}

resource "aws_route_table_association" "public" {
  subnet_id      = aws_subnet.public.id
  route_table_id = aws_route_table.public.id
}

resource "aws_security_group" "lab" {
  name_prefix = "${var.project_name}-"
  description = "No inbound rules. SSM-only administration; applications stay on loopback."
  vpc_id      = aws_vpc.lab.id
  # AWS provider removes default allow-all egress at creation; manage egress separately.
  ingress = []
  tags    = { Name = var.project_name }
}

resource "aws_vpc_security_group_egress_rule" "https" {
  security_group_id = aws_security_group.lab.id
  description       = "HTTPS for SSM agent, Amazon Linux repositories, Git, and container downloads"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_iam_role" "instance" {
  name_prefix = "${var.project_name}-"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "session_manager" {
  name = "session-manager-only"
  role = aws_iam_role.instance.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "ssm:UpdateInstanceInformation",
        "ssmmessages:CreateControlChannel",
        "ssmmessages:CreateDataChannel",
        "ssmmessages:OpenControlChannel",
        "ssmmessages:OpenDataChannel"
      ]
      # These agent registration/channel actions do not support resource scoping.
      Resource = "*"
    }]
  })
}

resource "aws_iam_instance_profile" "lab" {
  name_prefix = "${var.project_name}-"
  role        = aws_iam_role.instance.name
}

resource "aws_instance" "lab" {
  ami                         = var.ami_id != null ? var.ami_id : nonsensitive(data.aws_ssm_parameter.al2023[0].value)
  instance_type               = var.instance_type
  subnet_id                   = aws_subnet.public.id
  vpc_security_group_ids      = [aws_security_group.lab.id]
  associate_public_ip_address = true
  iam_instance_profile        = aws_iam_instance_profile.lab.name
  monitoring                  = false
  user_data                   = file("${path.module}/templates/bootstrap.sh")
  user_data_replace_on_change = true

  root_block_device {
    volume_type           = "gp3"
    volume_size           = var.root_volume_gib
    encrypted             = true
    delete_on_termination = true
    tags                  = { Name = "${var.project_name}-root", Project = var.project_name }
  }

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
    instance_metadata_tags      = "disabled"
  }

  credit_specification {
    cpu_credits = "standard"
  }

  lifecycle {
    # AWS releases an auto-assigned public IPv4 while this instance is stopped.
    # The provider then reads this launch-time setting as false, which would
    # otherwise force replacement even though the instance was created with it.
    ignore_changes = [associate_public_ip_address]
  }

  tags = { Name = var.project_name }

  depends_on = [
    aws_iam_role_policy.session_manager,
    aws_route_table_association.public,
    aws_vpc_security_group_egress_rule.https
  ]
}

resource "aws_security_group" "elasticsearch" {
  name_prefix = "${var.project_name}-elasticsearch-"
  description = "Elasticsearch HTTPS from the application host only; SSM-only administration."
  vpc_id      = aws_vpc.lab.id
  tags        = { Name = "${var.project_name}-elasticsearch" }
}

resource "aws_vpc_security_group_ingress_rule" "elasticsearch_https_from_application" {
  security_group_id            = aws_security_group.elasticsearch.id
  referenced_security_group_id = aws_security_group.lab.id
  description                  = "Private Elasticsearch HTTPS from the existing application security group"
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
}

resource "aws_vpc_security_group_egress_rule" "elasticsearch_https" {
  security_group_id = aws_security_group.elasticsearch.id
  description       = "HTTPS for SSM agent, Amazon Linux repositories, and future reviewed image downloads"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_iam_role" "elasticsearch_instance" {
  name_prefix = "${var.project_name}-es-"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "ec2.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "elasticsearch_session_manager" {
  name = "session-manager-only"
  role = aws_iam_role.elasticsearch_instance.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = [
        "ssm:UpdateInstanceInformation",
        "ssmmessages:CreateControlChannel",
        "ssmmessages:CreateDataChannel",
        "ssmmessages:OpenControlChannel",
        "ssmmessages:OpenDataChannel"
      ]
      # These SSM agent registration/channel actions do not support resource scoping.
      Resource = "*"
    }]
  })
}

resource "aws_iam_instance_profile" "elasticsearch" {
  name_prefix = "${var.project_name}-es-"
  role        = aws_iam_role.elasticsearch_instance.name
}

resource "aws_ebs_volume" "elasticsearch_data" {
  availability_zone = aws_subnet.public.availability_zone
  type              = "gp3"
  size              = 30
  encrypted         = true

  tags = {
    Name = "${var.project_name}-elasticsearch-data"
    Role = "elasticsearch-data"
  }

  lifecycle {
    # The lab is approved for permanent retirement. Keep the lifecycle block
    # explicit so the reviewed destroy plan can include this standalone volume.
    prevent_destroy = false
  }
}

resource "aws_instance" "elasticsearch" {
  count                       = var.enable_elasticsearch_instance ? 1 : 0
  ami                         = var.elasticsearch_ami_id != null ? var.elasticsearch_ami_id : nonsensitive(data.aws_ssm_parameter.elasticsearch_al2023[0].value)
  instance_type               = "t3.medium"
  availability_zone           = aws_subnet.public.availability_zone
  subnet_id                   = aws_subnet.public.id
  private_ip                  = var.elasticsearch_private_ip
  vpc_security_group_ids      = [aws_security_group.elasticsearch.id]
  associate_public_ip_address = true
  iam_instance_profile        = aws_iam_instance_profile.elasticsearch.name
  monitoring                  = false
  user_data = templatefile("${path.module}/templates/elasticsearch-bootstrap.sh", {
    data_volume_id = replace(aws_ebs_volume.elasticsearch_data.id, "-", "")
  })
  user_data_replace_on_change = true

  root_block_device {
    volume_type           = "gp3"
    volume_size           = 12
    encrypted             = true
    delete_on_termination = true
    tags = {
      Name = "${var.project_name}-elasticsearch-root"
      Role = "elasticsearch-root"
    }
  }

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
    instance_metadata_tags      = "disabled"
  }

  credit_specification {
    cpu_credits = "standard"
  }

  tags = {
    Name = "${var.project_name}-elasticsearch"
    Role = "elasticsearch"
  }

  lifecycle {
    # Keep the explicit public IPv4 request for creation, but do not replace a
    # stopped instance after AWS releases its temporary public IPv4 association.
    # This operational host treats bootstrap user data as first-launch-only.
    # Future template changes require a separately reviewed in-place rollout;
    # Terraform must not replace the existing Elasticsearch instance for them.
    ignore_changes = [associate_public_ip_address, user_data]

    precondition {
      condition     = aws_subnet.public.availability_zone == "us-east-2a"
      error_message = "The dedicated Elasticsearch instance and data volume must remain in us-east-2a."
    }
  }

  depends_on = [
    aws_iam_role_policy.elasticsearch_session_manager,
    aws_route_table_association.public,
    aws_vpc_security_group_egress_rule.elasticsearch_https
  ]
}

resource "aws_volume_attachment" "elasticsearch_data" {
  count                          = var.enable_elasticsearch_instance ? 1 : 0
  device_name                    = "/dev/sdh"
  volume_id                      = aws_ebs_volume.elasticsearch_data.id
  instance_id                    = aws_instance.elasticsearch[0].id
  force_detach                   = false
  stop_instance_before_detaching = true
}

resource "aws_scheduler_schedule_group" "lab_lifecycle" {
  name = "${var.project_name}-lifecycle"
}

resource "aws_ssm_document" "lab_lifecycle" {
  name            = "${var.project_name}-lifecycle"
  document_type   = "Command"
  document_format = "JSON"
  target_type     = "/AWS::EC2::Instance"

  content = jsonencode({
    schemaVersion = "2.2"
    description   = "Start, health-check, or gracefully stop platform-engineering-lab containers without modifying persistent data."
    parameters = {
      HostRole = {
        type              = "String"
        allowedValues     = ["application", "elasticsearch"]
        interpolationType = "ENV_VAR"
      }
      Action = {
        type              = "String"
        allowedValues     = ["StartAndHealth", "Health", "GracefulStop"]
        interpolationType = "ENV_VAR"
      }
    }
    mainSteps = [{
      action = "aws:runShellScript"
      name   = "labLifecycle"
      precondition = {
        StringEquals = ["platformType", "Linux"]
      }
      inputs = {
        timeoutSeconds = "600"
        runCommand     = [file("${path.module}/templates/lab-lifecycle.sh")]
      }
    }]
  })

  tags = { Name = "${var.project_name}-lifecycle" }
}

resource "aws_iam_role" "lab_scheduler" {
  name_prefix = "${var.project_name}-sched-"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "scheduler.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = {
        StringEquals = {
          "aws:SourceAccount" = data.aws_caller_identity.current.account_id
          "aws:SourceArn"     = aws_scheduler_schedule_group.lab_lifecycle.arn
        }
      }
    }]
  })
}

resource "aws_iam_role_policy" "lab_scheduler" {
  name = "exact-lab-instance-lifecycle"
  role = aws_iam_role.lab_scheduler.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "GracefulShutdownOnly"
        Effect = "Allow"
        Action = "ssm:SendCommand"
        Resource = concat(
          [aws_ssm_document.lab_lifecycle.arn, aws_instance.lab.arn],
          var.enable_elasticsearch_instance ? [aws_instance.elasticsearch[0].arn] : []
        )
      },
      {
        Sid    = "StopExactLabInstancesOnly"
        Effect = "Allow"
        Action = "ec2:StopInstances"
        Resource = concat(
          [aws_instance.lab.arn],
          var.enable_elasticsearch_instance ? [aws_instance.elasticsearch[0].arn] : []
        )
      }
    ]
  })
}

resource "aws_budgets_budget" "monthly" {
  provider     = aws.billing
  count        = var.budget_email == "" ? 0 : 1
  name         = "${var.project_name}-account-monthly"
  budget_type  = "COST"
  limit_amount = tostring(var.monthly_budget_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  # Alert on usage costs before promotional credits/refunds offset the bill.
  cost_types {
    include_credit = false
    include_refund = false
  }

  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.budget_email]
  }

}
