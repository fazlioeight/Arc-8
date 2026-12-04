env        = "uat"
account_id = "262370457331"
vpc_id     = "REPLACE_WITH_UAT_VPC_ID"
host_name  = "uat.arc8-mvp.site"

public_subnet_ids  = ["REPLACE_PUBLIC_A", "REPLACE_PUBLIC_B"]
private_subnet_ids = ["REPLACE_PRIVATE_A", "REPLACE_PRIVATE_B"]

create_edge      = true
create_iam_roles = false

db_instance_class  = "db.t4g.medium"
db_multi_az        = true
create_elasticache = true
