env        = "dev"
account_id = "624606539840"
vpc_id     = "vpc-0a6d84c6c56077b7a"
host_name  = "dev.arc8-mvp.site"

# platform-private-a, platform-private-b
private_subnet_ids = ["subnet-0029a4186af1a243f", "subnet-0b917e445a8be6f9f"]

# Dev keeps the ALB, WAF and certificate built by hand on 1 Dec
create_edge                    = false
existing_alb_security_group_id = "sg-07ddee5d907b97382"
existing_alb_name              = "arc8-alb"

# Dev creates its own IAM roles (with PlatformDeveloperBoundary) - apply IAM changes by hand
create_iam_roles = true

db_instance_class  = "db.t4g.micro"
db_multi_az        = false
create_elasticache = false

# Turn on after dev.arc8-mvp.site is cut over to ECS (until then it still reaches EC2)
create_healthcheck = false
