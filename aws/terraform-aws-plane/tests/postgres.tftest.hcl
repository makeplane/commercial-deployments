# RDS PostgreSQL deployment mode (cluster or single instance), storage settings, major version upgrades and the
# master password, and the bucket's CORS rule. Runs the data module on its own with mock providers.

mock_provider "aws" {
  mock_data "aws_iam_policy_document" {
    defaults = { json = "{\"Version\":\"2012-10-17\",\"Statement\":[]}" }
  }
  mock_data "aws_caller_identity" {
    defaults = { account_id = "123456789012", arn = "arn:aws:iam::123456789012:user/test" }
  }
  mock_data "aws_partition" {
    defaults = { partition = "aws", dns_suffix = "amazonaws.com" }
  }
  mock_data "aws_region" {
    defaults = { region = "us-east-1", name = "us-east-1" }
  }
  mock_resource "aws_kms_key" {
    defaults = { arn = "arn:aws:kms:us-east-1:123456789012:key/mock" }
  }
  mock_resource "aws_secretsmanager_secret" {
    defaults = { arn = "arn:aws:secretsmanager:us-east-1:123456789012:secret:plane/plane-test/mock-AbCdEf" }
  }
  mock_resource "aws_mq_broker" {
    defaults = { instances = [{ endpoints = ["amqps://b-mock.mq.us-east-1.on.aws:5671"] }] }
  }
}
mock_provider "random" {
  mock_resource "random_password" {
    defaults = { result = "mockmockmockmockmockmockmockmock" }
  }
}

variables {
  name                      = "plane-test"
  domain                    = "plane.example.com"
  vpc_id                    = "vpc-0123456789abcdef0"
  private_subnet_ids        = ["subnet-0a", "subnet-0b", "subnet-0c"]
  allowed_security_group_id = "sg-0123456789abcdef0"
  postgres = {
    engine_version        = "15.19"
    instance_class        = "db.m6gd.large"
    allocated_storage_gb  = 100
    storage_type          = "io1"
    iops                  = null
    backup_retention_days = 14
    deletion_protection   = true
    apply_immediately     = false
  }
  redis                = { engine_version = "8.2", node_type = "cache.t3.medium", replicas = 1 }
  rabbitmq             = { engine_version = "3.13", instance_type = "mq.m7g.medium", deployment_mode = "CLUSTER_MULTI_AZ" }
  opensearch           = { enabled = false, engine_version = "OpenSearch_2.19", instance_type = "r7g.large.search", instance_count = 2, volume_size_gb = 10, index_prefix = "plane" }
  bucket_force_destroy = false
  tags                 = {}
}

run "io1_default_iops" {
  command = plan
  module {
    source = "./modules/data"
  }

  assert {
    condition     = aws_rds_cluster.postgres[0].storage_type == "io1" && aws_rds_cluster.postgres[0].iops == 1000
    error_message = "io1 without iops must get 1000 IOPS, as today's module."
  }
}

run "gp3_small_no_iops" {
  command = plan
  module {
    source = "./modules/data"
  }
  variables {
    postgres = {
      engine_version        = "15.19"
      instance_class        = "db.m6gd.large"
      allocated_storage_gb  = 100
      storage_type          = "gp3"
      iops                  = null
      backup_retention_days = 14
      deletion_protection   = true
      apply_immediately     = false
    }
  }

  assert {
    condition     = aws_rds_cluster.postgres[0].storage_type == "gp3" && aws_rds_cluster.postgres[0].iops == null
    error_message = "gp3 under 400 GiB must not send IOPS (a fixed 3000 baseline)."
  }
}

# A major upgrade: install on 15, then change engine_version to 16 in the same state.
run "install_15" {
  module {
    source = "./modules/data"
  }

  assert {
    condition     = aws_rds_cluster.postgres[0].db_cluster_parameter_group_name == "plane-test-pg15" && aws_rds_cluster_parameter_group.postgres[0].family == "postgres15"
    error_message = "PostgreSQL 15 must use the postgres15 cluster parameter group."
  }
  assert {
    condition     = aws_rds_cluster.postgres[0].allow_major_version_upgrade && !aws_rds_cluster.postgres[0].apply_immediately
    error_message = "The cluster must allow major upgrades and leave changes to the maintenance window by default."
  }
}

run "major_upgrade_16" {
  command = plan
  module {
    source = "./modules/data"
  }
  variables {
    postgres = {
      engine_version        = "16.6"
      instance_class        = "db.m6gd.large"
      allocated_storage_gb  = 100
      storage_type          = "io1"
      iops                  = null
      backup_retention_days = 14
      deletion_protection   = true
      apply_immediately     = true
    }
  }

  assert {
    condition     = aws_rds_cluster_parameter_group.postgres[0].name == "plane-test-pg16" && aws_rds_cluster_parameter_group.postgres[0].family == "postgres16"
    error_message = "A major upgrade must plan a new parameter group of the new family, under a new name (created before the old one is deleted)."
  }
  assert {
    condition     = aws_rds_cluster.postgres[0].engine_version == "16.6" && aws_rds_cluster.postgres[0].allow_major_version_upgrade && aws_rds_cluster.postgres[0].apply_immediately
    error_message = "A major upgrade must plan the new engine version, allowed and applied immediately."
  }
}

# Not RDS-managed (its rotation broke Plane's connections): the module's password, in the module's own secret.
# Version 1 sets no keepers, so an install from before password_version keeps its password on upgrade.
run "postgres_password_version_default" {
  module {
    source = "./modules/data"
  }
  override_resource {
    target = aws_secretsmanager_secret.postgres
    values = { arn = "arn:aws:secretsmanager:us-east-1:123456789012:secret:plane/plane-test/postgres-AbCdEf" }
  }

  assert {
    condition     = random_password.postgres.keepers == null && random_password.postgres.length == 40 && !random_password.postgres.special
    error_message = "At the default password_version the password must have no keepers (40 characters, no specials)."
  }
  assert {
    condition     = aws_rds_cluster.postgres[0].manage_master_user_password != true && aws_rds_cluster.postgres[0].master_password == random_password.postgres.result
    error_message = "RDS must not manage the master password; the cluster must use the generated one."
  }
  assert {
    condition = (
      aws_secretsmanager_secret.postgres.name == "plane/plane-test/postgres" &&
      aws_secretsmanager_secret.postgres.kms_key_id == aws_kms_key.this.arn &&
      jsondecode(aws_secretsmanager_secret_version.postgres.secret_string) == { username = "plane", password = random_password.postgres.result }
    )
    error_message = "The secret must be KMS-encrypted with the module's key and hold the username and password plane-db reads."
  }
  assert {
    condition = (
      output.plane_inputs.postgres_secret_arn == aws_secretsmanager_secret.postgres.arn &&
      output.secret_arns.postgres == aws_secretsmanager_secret.postgres.arn
    )
    error_message = "plane-db and External Secrets' policy must use the module's postgres secret."
  }
  assert {
    condition = (
      sort(keys(output.secret_arns)) == tolist(["app_keys", "postgres", "rabbitmq", "redis"]) &&
      !anytrue([for a in values(output.secret_arns) : strcontains(a, ":secret:rds!")])
    )
    error_message = "External Secrets must be scoped to exactly the module's four secrets, none RDS-managed."
  }
}

run "postgres_password_version_bump" {
  module {
    source = "./modules/data"
  }
  variables {
    postgres = {
      engine_version        = "15.19"
      instance_class        = "db.m6gd.large"
      allocated_storage_gb  = 100
      storage_type          = "io1"
      iops                  = null
      backup_retention_days = 14
      deletion_protection   = true
      apply_immediately     = false
      password_version      = 2
    }
  }

  assert {
    condition     = random_password.postgres.keepers == tomap({ version = "2" })
    error_message = "postgres.password_version must reach the password's keepers."
  }
  assert {
    condition = (
      aws_rds_cluster.postgres[0].master_password == random_password.postgres.result &&
      jsondecode(aws_secretsmanager_secret_version.postgres.secret_string).password == random_password.postgres.result
    )
    error_message = "The cluster and the secret External Secrets reads must carry the rotated password."
  }
}

# The database log group is the module's (the cluster depends_on it): retention, the module's KMS key, and a key
# policy that lets CloudWatch Logs use the key for that log group only.
run "postgres_log_group" {
  command = plan
  module {
    source = "./modules/data"
  }

  assert {
    condition = (
      aws_cloudwatch_log_group.postgres.name == "/aws/rds/cluster/plane-test-pg/postgresql" &&
      aws_rds_cluster.postgres[0].cluster_identifier == "plane-test-pg" &&
      contains(aws_rds_cluster.postgres[0].enabled_cloudwatch_logs_exports, "postgresql")
    )
    error_message = "The log group must have the exact name RDS exports the cluster's postgresql log to."
  }
  assert {
    condition     = aws_cloudwatch_log_group.postgres.retention_in_days == 90 && aws_cloudwatch_log_group.postgres.kms_key_id == aws_kms_key.this.arn
    error_message = "The log group must expire after 90 days by default and be encrypted with the module's KMS key."
  }
  assert {
    condition = anytrue([
      for st in data.aws_iam_policy_document.kms.statement : (
        st.sid == "CloudWatchLogsPostgresLogGroup" &&
        one([for p in st.principals : p.identifiers if p.type == "Service"]) == toset(["logs.us-east-1.amazonaws.com"]) &&
        one([for c in st.condition : c.values if c.variable == "kms:EncryptionContext:aws:logs:arn" && c.test == "ArnEquals"]) == tolist(["arn:aws:logs:us-east-1:123456789012:log-group:/aws/rds/cluster/plane-test-pg/postgresql"])
      )
    ])
    error_message = "The key policy must let CloudWatch Logs in this region use the key only for the module's database log group."
  }
}

run "postgres_log_retention_input" {
  module {
    source = "./modules/data"
  }
  variables {
    postgres = {
      engine_version        = "15.19"
      instance_class        = "db.m6gd.large"
      allocated_storage_gb  = 100
      storage_type          = "io1"
      iops                  = null
      backup_retention_days = 14
      deletion_protection   = true
      apply_immediately     = false
      log_retention_days    = 365
    }
  }

  assert {
    condition     = aws_cloudwatch_log_group.postgres.retention_in_days == 365
    error_message = "postgres.log_retention_days must reach the log group."
  }
}

# Default deployment_mode: the Multi-AZ DB cluster, no DB instance.
run "default_multi_az_cluster" {
  command = plan
  module {
    source = "./modules/data"
  }

  assert {
    condition     = length(aws_rds_cluster.postgres) == 1 && length(aws_rds_cluster_parameter_group.postgres) == 1
    error_message = "By default the module must create the Multi-AZ DB cluster and its parameter group."
  }
  assert {
    condition     = length(aws_db_instance.postgres) == 0 && length(aws_db_parameter_group.postgres) == 0
    error_message = "By default the module must create no DB instance or DB parameter group."
  }
}

run "single_instance" {
  command = plan
  module {
    source = "./modules/data"
  }
  variables {
    postgres = {
      deployment_mode       = "single_instance"
      engine_version        = "15.19"
      instance_class        = "db.m6gd.large"
      allocated_storage_gb  = 100
      storage_type          = "io1"
      iops                  = null
      backup_retention_days = 14
      deletion_protection   = true
      apply_immediately     = false
    }
  }

  assert {
    condition     = length(aws_rds_cluster.postgres) == 0 && length(aws_rds_cluster_parameter_group.postgres) == 0
    error_message = "single_instance must create no DB cluster or cluster parameter group."
  }
  assert {
    condition = (
      length(aws_db_instance.postgres) == 1 &&
      aws_db_instance.postgres[0].identifier == "plane-test-pg" &&
      aws_db_instance.postgres[0].engine == "postgres" &&
      aws_db_instance.postgres[0].multi_az == false &&
      aws_db_instance.postgres[0].publicly_accessible == false &&
      aws_db_instance.postgres[0].storage_type == "io1" && aws_db_instance.postgres[0].iops == 1000
    )
    error_message = "single_instance must create one private Single-AZ DB instance, with the same storage defaults as the cluster."
  }
  assert {
    condition = (
      aws_db_instance.postgres[0].storage_encrypted &&
      aws_db_instance.postgres[0].kms_key_id == aws_kms_key.this.arn &&
      aws_db_instance.postgres[0].performance_insights_kms_key_id == aws_kms_key.this.arn
    )
    error_message = "The DB instance must be encrypted with the module's KMS key."
  }
  assert {
    condition = (
      aws_db_parameter_group.postgres[0].family == "postgres15" &&
      aws_db_instance.postgres[0].parameter_group_name == "plane-test-pg15" &&
      anytrue([for p in aws_db_parameter_group.postgres[0].parameter : p.name == "rds.force_ssl" && p.value == "1"])
    )
    error_message = "The DB instance must use a postgres15 parameter group that requires TLS (rds.force_ssl = 1)."
  }
  assert {
    condition = (
      aws_db_instance.postgres[0].deletion_protection &&
      !aws_db_instance.postgres[0].skip_final_snapshot &&
      aws_db_instance.postgres[0].final_snapshot_identifier == "plane-test-pg-final" &&
      aws_db_instance.postgres[0].backup_retention_period == 14
    )
    error_message = "The DB instance must keep deletion protection, 14 days of backups and a final snapshot named <name>-pg-final."
  }
  assert {
    condition = (
      aws_cloudwatch_log_group.postgres.name == "/aws/rds/instance/plane-test-pg/postgresql" &&
      contains(aws_db_instance.postgres[0].enabled_cloudwatch_logs_exports, "postgresql") &&
      local.postgres_log_group_arn == "arn:aws:logs:us-east-1:123456789012:log-group:/aws/rds/instance/plane-test-pg/postgresql"
    )
    error_message = "The log group (and the key policy's ARN) must have the exact name RDS exports a DB instance's postgresql log to."
  }
  assert {
    condition = (
      aws_db_instance.postgres[0].password == random_password.postgres.result &&
      jsondecode(aws_secretsmanager_secret_version.postgres.secret_string).username == aws_db_instance.postgres[0].username
    )
    error_message = "The DB instance and the secret must carry the same user and generated password."
  }
}

# With mocks applied, Plane's inputs must point at the instance.
run "single_instance_plane_inputs" {
  module {
    source = "./modules/data"
  }
  variables {
    postgres = {
      deployment_mode       = "single_instance"
      engine_version        = "15.19"
      instance_class        = "db.m6gd.large"
      allocated_storage_gb  = 100
      storage_type          = "io1"
      iops                  = null
      backup_retention_days = 14
      deletion_protection   = true
      apply_immediately     = false
    }
  }

  assert {
    condition = (
      output.plane_inputs.postgres_host == aws_db_instance.postgres[0].address &&
      output.plane_inputs.postgres_port == aws_db_instance.postgres[0].port &&
      output.plane_inputs.postgres_db == "plane"
    )
    error_message = "Plane must connect to the DB instance's address, port and database."
  }
}

# Before Plane is installed (no domain) the bucket gets no CORS rule; with a domain it allows only that origin.
run "no_domain_no_cors" {
  command = plan
  module {
    source = "./modules/data"
  }
  variables {
    domain = null
  }

  assert {
    condition     = length(aws_s3_bucket_cors_configuration.uploads) == 0
    error_message = "Without a domain the bucket must get no CORS rule."
  }
}

run "domain_cors" {
  command = plan
  module {
    source = "./modules/data"
  }

  assert {
    condition     = one(aws_s3_bucket_cors_configuration.uploads[0].cors_rule).allowed_origins == toset(["https://plane.example.com"])
    error_message = "With a domain the bucket must allow CORS from that origin only."
  }
}
