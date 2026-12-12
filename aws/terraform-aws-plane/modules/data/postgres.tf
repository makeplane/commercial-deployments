# RDS for PostgreSQL: a Multi-AZ DB cluster (1 writer + 2 readable standbys, default) or one Single-AZ DB instance
# (postgres.deployment_mode = "single_instance").
# Plane connects as the master user, with a module-generated password (in Secrets Manager and in
# Terraform state, as on GCP and Azure); nothing rotates it automatically (postgres.password_version).

locals {
  postgres_major   = split(".", var.postgres.engine_version)[0]
  postgres_cluster = var.postgres.deployment_mode == "multi_az_cluster"
  # io1/io2 need IOPS (1000 by default); gp3 below 400 GiB takes none.
  postgres_iops = var.postgres.storage_type == "gp3" ? var.postgres.iops : coalesce(var.postgres.iops, 1000)

  # What Plane connects to, from whichever of the two is created.
  postgres_endpoint = local.postgres_cluster ? aws_rds_cluster.postgres[0].endpoint : aws_db_instance.postgres[0].address
  postgres_port     = local.postgres_cluster ? aws_rds_cluster.postgres[0].port : aws_db_instance.postgres[0].port
  postgres_db       = local.postgres_cluster ? aws_rds_cluster.postgres[0].database_name : aws_db_instance.postgres[0].db_name

  # The name RDS writes the postgresql log export to; it uses this group when it already exists.
  postgres_log_group     = "/aws/rds/${local.postgres_cluster ? "cluster" : "instance"}/${var.name}-pg/postgresql"
  postgres_log_group_arn = "arn:${data.aws_partition.current.partition}:logs:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:log-group:${local.postgres_log_group}"
}

# Created before the cluster, so RDS doesn't create its own (no retention, kept after destroy).
resource "aws_cloudwatch_log_group" "postgres" {
  # checkov:skip=CKV_AWS_338:Retention is postgres.log_retention_days (default 90, as the EKS control-plane logs).
  name              = local.postgres_log_group
  retention_in_days = var.postgres.log_retention_days
  kms_key_id        = aws_kms_key.this.arn

  tags = var.tags
}

resource "aws_db_subnet_group" "postgres" {
  name       = "${var.name}-pg"
  subnet_ids = var.private_subnet_ids

  tags = var.tags
}

resource "aws_security_group" "postgres" {
  name        = "${var.name}-pg"
  description = "Plane PostgreSQL: reachable only from the EKS nodes"
  vpc_id      = var.vpc_id

  tags = merge(var.tags, { Name = "${var.name}-pg" })
}

resource "aws_vpc_security_group_ingress_rule" "postgres" {
  security_group_id            = aws_security_group.postgres.id
  referenced_security_group_id = var.allowed_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  description                  = "PostgreSQL from the EKS nodes"
}

resource "aws_rds_cluster_parameter_group" "postgres" {
  count = local.postgres_cluster ? 1 : 0

  name        = "${var.name}-pg${local.postgres_major}"
  family      = "postgres${local.postgres_major}"
  description = "Plane PostgreSQL: TLS required"

  # Static on Multi-AZ DB clusters: AWS records it as pending-reboot, so say so, or every plan shows a
  # change. The cluster is created with this group, so it's in effect from the start.
  parameter {
    name         = "rds.force_ssl"
    value        = "1"
    apply_method = "pending-reboot"
  }

  tags = var.tags

  # A major upgrade needs a group of the new family: create it (new name) before the old one goes.
  lifecycle {
    create_before_destroy = true
  }
}

resource "random_password" "postgres" {
  length  = 40
  special = false

  # No keepers at version 1: adding them to an existing password would replace it, so upgrades keep the password.
  keepers = var.postgres.password_version == 1 ? null : { version = var.postgres.password_version }
}

# The cluster and its parameter group got a count with deployment_mode: keep installs from before in place.
moved {
  from = aws_rds_cluster.postgres
  to   = aws_rds_cluster.postgres[0]
}

moved {
  from = aws_rds_cluster_parameter_group.postgres
  to   = aws_rds_cluster_parameter_group.postgres[0]
}

resource "aws_rds_cluster" "postgres" {
  count = local.postgres_cluster ? 1 : 0

  # checkov:skip=CKV2_AWS_27:Logging every statement risks capturing personal data and adds cost; enable through the parameter group if needed.
  # checkov:skip=CKV_AWS_162:Plane authenticates with the module-generated password, not IAM database auth.
  # checkov:skip=CKV_AWS_133:Defaults to 14 days (postgres.backup_retention_days); checkov can't read optional() defaults.
  # checkov:skip=CKV_AWS_139:Defaults to true (postgres.deletion_protection); checkov can't read optional() defaults.
  # checkov:skip=CKV2_AWS_8:An AWS Backup plan is planned (A25); RDS keeps automated backups (14 days) and a final snapshot meanwhile.
  cluster_identifier = "${var.name}-pg"

  engine         = "postgres"
  engine_version = var.postgres.engine_version
  # Only the engine_version input changes the major version; RDS never does it on its own.
  allow_major_version_upgrade = true
  apply_immediately           = var.postgres.apply_immediately
  db_cluster_instance_class   = var.postgres.instance_class
  storage_type                = var.postgres.storage_type
  allocated_storage           = var.postgres.allocated_storage_gb
  iops                        = local.postgres_iops

  database_name   = "plane"
  master_username = "plane"
  # Not RDS-managed (no manage_master_user_password): its 7-day rotation broke Plane's connections each
  # time. On an install from before, the apply turns it off and sets this password in place.
  master_password = random_password.postgres.result

  db_subnet_group_name            = aws_db_subnet_group.postgres.name
  vpc_security_group_ids          = [aws_security_group.postgres.id]
  db_cluster_parameter_group_name = aws_rds_cluster_parameter_group.postgres[0].name

  storage_encrypted = true
  kms_key_id        = aws_kms_key.this.arn

  backup_retention_period   = var.postgres.backup_retention_days
  copy_tags_to_snapshot     = true
  deletion_protection       = var.postgres.deletion_protection
  skip_final_snapshot       = false
  final_snapshot_identifier = "${var.name}-pg-final"

  performance_insights_enabled    = true
  performance_insights_kms_key_id = aws_kms_key.this.arn

  enabled_cloudwatch_logs_exports = ["postgresql"]

  tags = var.tags

  depends_on = [aws_cloudwatch_log_group.postgres]
}

resource "aws_db_parameter_group" "postgres" {
  count = local.postgres_cluster ? 0 : 1

  name        = "${var.name}-pg${local.postgres_major}"
  family      = "postgres${local.postgres_major}"
  description = "Plane PostgreSQL: TLS required"

  parameter {
    name  = "rds.force_ssl"
    value = "1"
  }

  tags = var.tags

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_db_instance" "postgres" {
  # checkov:skip=CKV_AWS_157:Single-AZ by choice (postgres.deployment_mode = "single_instance"); the default is a Multi-AZ DB cluster.
  # checkov:skip=CKV_AWS_161:Plane authenticates with the module-generated password, not IAM database auth.
  # checkov:skip=CKV_AWS_118:Enhanced monitoring needs its own IAM role; CloudWatch metrics and Performance Insights are on.
  count = local.postgres_cluster ? 0 : 1

  identifier = "${var.name}-pg"

  engine                      = "postgres"
  engine_version              = var.postgres.engine_version
  allow_major_version_upgrade = true
  auto_minor_version_upgrade  = true
  apply_immediately           = var.postgres.apply_immediately
  instance_class              = var.postgres.instance_class
  multi_az                    = false
  storage_type                = var.postgres.storage_type
  allocated_storage           = var.postgres.allocated_storage_gb
  iops                        = local.postgres_iops

  db_name             = "plane"
  username            = "plane"
  password            = random_password.postgres.result
  publicly_accessible = false

  db_subnet_group_name   = aws_db_subnet_group.postgres.name
  vpc_security_group_ids = [aws_security_group.postgres.id]
  parameter_group_name   = aws_db_parameter_group.postgres[0].name

  storage_encrypted = true
  kms_key_id        = aws_kms_key.this.arn

  backup_retention_period   = var.postgres.backup_retention_days
  copy_tags_to_snapshot     = true
  deletion_protection       = var.postgres.deletion_protection
  skip_final_snapshot       = false
  final_snapshot_identifier = "${var.name}-pg-final"

  performance_insights_enabled    = true
  performance_insights_kms_key_id = aws_kms_key.this.arn

  enabled_cloudwatch_logs_exports = ["postgresql"]

  tags = var.tags

  depends_on = [aws_cloudwatch_log_group.postgres]
}
