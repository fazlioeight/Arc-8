env        = "dev"
account_id = "624606539840"
host_name  = "dev.arc8-mvp.site"

# 30/31 so the old EC2 rule (priority 10) keeps serving users until the cutover
backend_rule_priority  = 30
frontend_rule_priority = 31

frontend_desired_count = 1
backend_desired_count  = 1
