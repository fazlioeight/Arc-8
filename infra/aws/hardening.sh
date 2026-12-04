#!/usr/bin/env bash
# Production hardening on top of ecs/deploy-ecs.sh. Reference script: run section by section.
set -euo pipefail
export AWS_REGION=us-east-2
CLUSTER=arc8
ALB_ARN=arn:aws:elasticloadbalancing:...      # from deploy-ecs.sh step 7
ALARM_EMAIL=ops@example.com

############ 1. WAF on the ALB ############
WAF_ARN=$(aws wafv2 create-web-acl --name arc8-waf --scope REGIONAL --default-action Allow={} \
  --visibility-config SampledRequestsEnabled=true,CloudWatchMetricsEnabled=true,MetricName=arc8-waf \
  --rules '[
   {"Name":"common","Priority":1,"OverrideAction":{"None":{}},"Statement":{"ManagedRuleGroupStatement":{"VendorName":"AWS","Name":"AWSManagedRulesCommonRuleSet"}},
    "VisibilityConfig":{"SampledRequestsEnabled":true,"CloudWatchMetricsEnabled":true,"MetricName":"common"}},
   {"Name":"bad-inputs","Priority":2,"OverrideAction":{"None":{}},"Statement":{"ManagedRuleGroupStatement":{"VendorName":"AWS","Name":"AWSManagedRulesKnownBadInputsRuleSet"}},
    "VisibilityConfig":{"SampledRequestsEnabled":true,"CloudWatchMetricsEnabled":true,"MetricName":"bad-inputs"}},
   {"Name":"rate-limit","Priority":3,"Action":{"Block":{}},"Statement":{"RateBasedStatement":{"Limit":2000,"AggregateKeyType":"IP"}},
    "VisibilityConfig":{"SampledRequestsEnabled":true,"CloudWatchMetricsEnabled":true,"MetricName":"rate-limit"}}]' \
  --query Summary.ARN --output text)
aws wafv2 associate-web-acl --web-acl-arn $WAF_ARN --resource-arn $ALB_ARN

############ 2. Autoscaling (backend 2-6 tasks on CPU 60%) ############
aws application-autoscaling register-scalable-target --service-namespace ecs \
  --resource-id service/$CLUSTER/arc8-backend --scalable-dimension ecs:service:DesiredCount --min-capacity 2 --max-capacity 6
aws application-autoscaling put-scaling-policy --service-namespace ecs --resource-id service/$CLUSTER/arc8-backend \
  --scalable-dimension ecs:service:DesiredCount --policy-name cpu60 --policy-type TargetTrackingScaling \
  --target-tracking-scaling-policy-configuration '{"TargetValue":60.0,"PredefinedMetricSpecification":{"PredefinedMetricType":"ECSServiceAverageCPUUtilization"},"ScaleInCooldown":300,"ScaleOutCooldown":60}'

############ 3. Alarms -> SNS email ############
TOPIC=$(aws sns create-topic --name arc8-alarms --query TopicArn --output text)
aws sns subscribe --topic-arn $TOPIC --protocol email --notification-endpoint $ALARM_EMAIL
ALB_DIM=$(echo $ALB_ARN | sed 's|.*:loadbalancer/||')
alarm(){ aws cloudwatch put-metric-alarm --alarm-name "arc8-$1" --namespace "$2" --metric-name "$3" --dimensions "${@:7}" \
  --statistic "$4" --period 300 --evaluation-periods 2 --threshold "$5" --comparison-operator "$6" --alarm-actions $TOPIC --treat-missing-data notBreaching; }
alarm alb-5xx        AWS/ApplicationELB HTTPCode_Target_5XX_Count Sum 10 GreaterThanThreshold Name=LoadBalancer,Value=$ALB_DIM
alarm backend-cpu    AWS/ECS CPUUtilization Average 80 GreaterThanThreshold Name=ClusterName,Value=$CLUSTER Name=ServiceName,Value=arc8-backend
alarm backend-memory AWS/ECS MemoryUtilization Average 85 GreaterThanThreshold Name=ClusterName,Value=$CLUSTER Name=ServiceName,Value=arc8-backend
alarm rds-cpu        AWS/RDS CPUUtilization Average 80 GreaterThanThreshold Name=DBInstanceIdentifier,Value=arc8-db
alarm rds-storage    AWS/RDS FreeStorageSpace Average 5368709120 LessThanThreshold Name=DBInstanceIdentifier,Value=arc8-db

############ 4. Backups, versioning, audit ############
aws rds modify-db-instance --db-instance-identifier arc8-db --backup-retention-period 14 --apply-immediately
# DOCS_BUCKET: versioning on (protects against overwrite and delete)
#   aws s3api put-bucket-versioning --bucket $DOCS_BUCKET --versioning-configuration Status=Enabled
# CloudTrail (management events) to a locked-down S3 bucket:
#   aws cloudtrail create-trail --name arc8-trail --s3-bucket-name <trail-bucket> --is-multi-region-trail --enable-log-file-validation
#   aws cloudtrail start-logging --name arc8-trail
# GuardDuty:  aws guardduty create-detector --enable
