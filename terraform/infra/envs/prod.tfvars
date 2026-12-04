env        = "prod"
account_id = "974992035495"
vpc_id     = "REPLACE_WITH_PROD_VPC_ID"
host_name  = "app.arc8-mvp.site"

public_subnet_ids  = ["REPLACE_PUBLIC_A", "REPLACE_PUBLIC_B"]
private_subnet_ids = ["REPLACE_PRIVATE_A", "REPLACE_PRIVATE_B"]

create_edge      = true
create_iam_roles = false

db_instance_class     = "db.m7g.large"
db_multi_az           = true
deletion_protection   = true
backup_retention_days = 14
create_elasticache    = true
log_retention_days    = 365
