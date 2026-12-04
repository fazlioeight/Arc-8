env        = "test"
account_id = "904883674541"
vpc_id     = "REPLACE_WITH_TEST_VPC_ID"
host_name  = "test.arc8-mvp.site"

# platform-public-a, platform-public-b / platform-private-a, platform-private-b
public_subnet_ids  = ["REPLACE_PUBLIC_A", "REPLACE_PUBLIC_B"]
private_subnet_ids = ["REPLACE_PRIVATE_A", "REPLACE_PRIVATE_B"]

create_edge      = true
create_iam_roles = false # AltDigital creates arc8-test-task-exec, -backend-task, -healthcheck

db_instance_class  = "db.t4g.micro"
db_multi_az        = false
create_elasticache = false
