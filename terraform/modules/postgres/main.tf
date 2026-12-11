data "aws_ami" "amazon_linux" {
  most_recent = true
  owners      = ["amazon"]

  filter {
    name   = "name"
    values = ["al2023-ami-*-x86_64"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

resource "random_password" "postgres" {
  length  = 32
  special = false
}

resource "aws_security_group" "postgres" {
  name_prefix = "${lower(var.name_prefix)}-postgres-"
  description = "Security group for Postgres"

  # Rules are separate aws_vpc_security_group_*_rule resources (below), not
  # inline blocks, so the allowlist can be a for_each over a variable-length set.

  tags = {
    Name        = "${lower(var.name_prefix)}-postgres"
    owner_email = var.owner_email
  }

  lifecycle {
    precondition {
      # Default quota is 60 inbound rules per security group.
      condition     = length(var.db_ingress_cidrs) + length(var.ssh_ingress_cidr) <= 58
      error_message = "Too many ingress CIDRs for one security group (limit 60 rules). Request a quota increase or narrow the allowlist."
    }
  }
}

# Postgres is reachable only from the CIDRs in var.db_ingress_cidrs: Confluent's
# managed-connector egress ranges (fetched by ../../aws-shared/scripts/
# confluent_egress_ips.py) plus any operator-supplied extras. TLS is enforced on
# top of this by the pg_hba.conf written in user_data.sh.
resource "aws_vpc_security_group_ingress_rule" "postgres" {
  for_each = toset(var.db_ingress_cidrs)

  security_group_id = aws_security_group.postgres.id
  ip_protocol       = "tcp"
  from_port         = 5432
  to_port           = 5432
  cidr_ipv4         = each.value
  description       = "PostgreSQL over TLS from Confluent managed connector egress"

  tags = {
    owner_email = var.owner_email
  }
}

resource "aws_vpc_security_group_ingress_rule" "ssh" {
  for_each = toset(var.ssh_ingress_cidr)

  security_group_id = aws_security_group.postgres.id
  ip_protocol       = "tcp"
  from_port         = 22
  to_port           = 22
  cidr_ipv4         = each.value
  description       = "SSH access"

  tags = {
    owner_email = var.owner_email
  }
}

# Egress stays open: the host pulls the Postgres image and OS packages.
resource "aws_vpc_security_group_egress_rule" "postgres" {
  security_group_id = aws_security_group.postgres.id
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"

  tags = {
    owner_email = var.owner_email
  }
}

resource "aws_instance" "postgres" {
  ami                    = data.aws_ami.amazon_linux.id
  instance_type          = var.instance_type
  vpc_security_group_ids = [aws_security_group.postgres.id]
  key_name               = var.key_pair_name != "" ? var.key_pair_name : null

  # Seed SQL is injected as gzip+base64 (EC2 user_data has a 16KB limit;
  # the 198-row driver_race_history seed exceeds that uncompressed).
  user_data = templatefile("${path.module}/user_data.sh", {
    tls_common_name              = "${lower(var.name_prefix)}-postgres"
    driver_race_history_seed_b64 = base64gzip(file("${path.module}/../../../datagen/data/driver_race_history_seed.sql"))
    max_replication_slots        = var.max_replication_slots
    postgres_password            = random_password.postgres.result
  })

  # A password rotation must replace and reseed the instance. Do not enable
  # user_data_replace_on_change: routine attendee-count changes must not
  # replace a live shared database. See the migration runbook for the explicit
  # replacement required when changing other boot-time settings.
  lifecycle {
    replace_triggered_by = [random_password.postgres]
  }

  # IMDSv2 only: user_data holds the database password, so block the
  # unauthenticated v1 metadata endpoint.
  metadata_options {
    http_endpoint = "enabled"
    http_tokens   = "required"
  }

  root_block_device {
    volume_size = 30
    volume_type = "gp3"
  }

  tags = {
    Name        = "${lower(var.name_prefix)}-postgres"
    owner_email = var.owner_email
  }
}

# -----------------------------------------------------------------------------
# Scheduled teardown
#
# Workshop databases were being left running for weeks. When
# teardown_after_hours > 0, a one-time EventBridge Scheduler job terminates the
# instance that long after it was created. The container's data lives in the
# instance's writable layer and is reproducible from the checked-in seed, so
# nothing is lost that a rebuild would not restore.
#
# Termination happens outside Terraform, so the instance will show as missing
# on the next plan (a plan/apply recreates it). `terraform destroy` still
# cleans up everything else.
# -----------------------------------------------------------------------------
locals {
  teardown_enabled = var.teardown_after_hours > 0
}

# Pins the teardown clock. The timestamp is fixed when the instance is created
# (and reset when it is replaced), so later applies do not push the deadline out
# or try to schedule a time in the past.
resource "time_static" "created" {
  count    = local.teardown_enabled ? 1 : 0
  triggers = { instance_id = aws_instance.postgres.id }
}

data "aws_iam_policy_document" "scheduler_assume" {
  count = local.teardown_enabled ? 1 : 0

  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["scheduler.amazonaws.com"]
    }
  }
}

data "aws_caller_identity" "current" {}

resource "aws_iam_role" "teardown" {
  count = local.teardown_enabled ? 1 : 0

  name_prefix        = "${lower(var.name_prefix)}-pg-teardown-"
  assume_role_policy = data.aws_iam_policy_document.scheduler_assume[0].json

  tags = {
    owner_email = var.owner_email
  }
}

resource "aws_iam_role_policy" "teardown" {
  count = local.teardown_enabled ? 1 : 0

  name = "terminate-postgres-instance"
  role = aws_iam_role.teardown[0].id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "ec2:TerminateInstances"
      Resource = "arn:aws:ec2:${var.aws_region}:${data.aws_caller_identity.current.account_id}:instance/${aws_instance.postgres.id}"
    }]
  })
}

resource "aws_scheduler_schedule" "teardown" {
  count = local.teardown_enabled ? 1 : 0

  name_prefix = "${lower(var.name_prefix)}-pg-teardown-"
  description = "Terminate the shared Postgres host ${var.teardown_after_hours}h after creation (owner: ${var.owner_email})"

  flexible_time_window {
    mode = "OFF"
  }

  schedule_expression          = "at(${formatdate("YYYY-MM-DD'T'hh:mm:ss", timeadd(time_static.created[0].rfc3339, "${var.teardown_after_hours}h"))})"
  schedule_expression_timezone = "UTC"

  target {
    # EventBridge Scheduler "universal target": calls ec2:TerminateInstances directly.
    arn      = "arn:aws:scheduler:::aws-sdk:ec2:terminateInstances"
    role_arn = aws_iam_role.teardown[0].arn
    input    = jsonencode({ InstanceIds = [aws_instance.postgres.id] })
  }

  depends_on = [aws_iam_role_policy.teardown]
}
