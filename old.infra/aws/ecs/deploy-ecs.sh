#!/usr/bin/env bash
# Arc8 -> AWS ECS Fargate. REFERENCE SCRIPT: read it, run it section by section
# (copy/paste or `bash -x`), and check each result. Not tested against your account.
set -euo pipefail

############ 0. Fill these in ############
export AWS_REGION=us-east-2
export APP_DOMAIN=app.example.com          # DNS name users will open
export CERT_ARN=arn:aws:acm:us-east-2:111111111111:certificate/xxxx   # ACM cert for APP_DOMAIN (same region as ALB), DNS-validated via a CNAME in GoDaddy
export VPC_ID=vpc-xxxxxxxx
export PUBLIC_SUBNETS="subnet-aaa subnet-bbb"     # ALB (2 AZs)
export PRIVATE_SUBNETS="subnet-ccc subnet-ddd"    # tasks, RDS, Redis, EFS (same 2 AZs)
export DOCS_BUCKET=arc8-docs-$(aws sts get-caller-identity --query Account --output text)
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
ECR=$ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com
CLUSTER=arc8

############ 1. ECR + build + push ############
for r in arc8-backend arc8-frontend; do
  aws ecr create-repository --repository-name $r --image-scanning-configuration scanOnPush=true \
    --encryption-configuration encryptionType=KMS >/dev/null 2>&1 || true
done
aws ecr get-login-password | docker login --username AWS --password-stdin $ECR
# run from the project root; frontend/Dockerfile.aws and frontend/nginx.aws.conf are already in place
docker buildx build --platform linux/amd64 -t $ECR/arc8-backend:latest  --push ./backend
docker buildx build --platform linux/amd64 -f frontend/Dockerfile.aws \
  --build-arg REACT_APP_API_BASE="" -t $ECR/arc8-frontend:latest --push ./frontend

############ 2. Logs, bucket ############
for g in /ecs/arc8-backend /ecs/arc8-frontend; do
  aws logs create-log-group --log-group-name $g 2>/dev/null || true
  aws logs put-retention-policy --log-group-name $g --retention-in-days 365   # HIPAA audit: raise to 2557 (7y) for audit data
done
aws s3api create-bucket --bucket $DOCS_BUCKET --region $AWS_REGION \
  --create-bucket-configuration LocationConstraint=$AWS_REGION
aws s3api put-public-access-block --bucket $DOCS_BUCKET --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
aws s3api put-bucket-encryption --bucket $DOCS_BUCKET --server-side-encryption-configuration \
  '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"aws:kms"}}]}'

############ 3. IAM roles ############
cat > /tmp/trust.json <<'JSON'
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ecs-tasks.amazonaws.com"},"Action":"sts:AssumeRole"}]}
JSON
aws iam create-role --role-name arc8-task-execution-role --assume-role-policy-document file:///tmp/trust.json
aws iam attach-role-policy --role-name arc8-task-execution-role \
  --policy-arn arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy
aws iam put-role-policy --role-name arc8-task-execution-role --policy-name read-arc8-secrets --policy-document \
  "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":[\"secretsmanager:GetSecretValue\"],\"Resource\":\"arn:aws:secretsmanager:$AWS_REGION:$ACCOUNT_ID:secret:arc8/*\"}]}"
aws iam create-role --role-name arc8-task-role --assume-role-policy-document file:///tmp/trust.json
aws iam put-role-policy --role-name arc8-task-role --policy-name arc8-app --policy-document "{
 \"Version\":\"2012-10-17\",\"Statement\":[
  {\"Effect\":\"Allow\",\"Action\":[\"s3:GetObject\",\"s3:PutObject\",\"s3:DeleteObject\",\"s3:ListBucket\"],
   \"Resource\":[\"arn:aws:s3:::$DOCS_BUCKET\",\"arn:aws:s3:::$DOCS_BUCKET/*\"]},
  {\"Effect\":\"Allow\",\"Action\":[\"kms:Decrypt\",\"kms:GenerateDataKey\"],\"Resource\":\"*\"},
  {\"Effect\":\"Allow\",\"Action\":[\"elasticfilesystem:ClientMount\",\"elasticfilesystem:ClientWrite\"],\"Resource\":\"*\"},
  {\"Effect\":\"Allow\",\"Action\":[\"ssmmessages:CreateControlChannel\",\"ssmmessages:CreateDataChannel\",\"ssmmessages:OpenControlChannel\",\"ssmmessages:OpenDataChannel\"],\"Resource\":\"*\"}
 ]}"

############ 4. Security groups ############
mk_sg(){ aws ec2 create-security-group --group-name "$1" --description "$1" --vpc-id $VPC_ID --query GroupId --output text; }
ALB_SG=$(mk_sg arc8-alb); SVC_SG=$(mk_sg arc8-svc); DB_SG=$(mk_sg arc8-db); REDIS_SG=$(mk_sg arc8-redis); EFS_SG=$(mk_sg arc8-efs)
aws ec2 authorize-security-group-ingress --group-id $ALB_SG --protocol tcp --port 443 --cidr 0.0.0.0/0
aws ec2 authorize-security-group-ingress --group-id $ALB_SG --protocol tcp --port 80  --cidr 0.0.0.0/0
aws ec2 authorize-security-group-ingress --group-id $SVC_SG --protocol tcp --port 8000 --source-group $ALB_SG
aws ec2 authorize-security-group-ingress --group-id $SVC_SG --protocol tcp --port 3000 --source-group $ALB_SG
aws ec2 authorize-security-group-ingress --group-id $DB_SG    --protocol tcp --port 5432 --source-group $SVC_SG
aws ec2 authorize-security-group-ingress --group-id $REDIS_SG --protocol tcp --port 6379 --source-group $SVC_SG
aws ec2 authorize-security-group-ingress --group-id $EFS_SG   --protocol tcp --port 2049 --source-group $SVC_SG

############ 5. Data stores ############
aws rds create-db-subnet-group --db-subnet-group-name arc8-db --db-subnet-group-description arc8 --subnet-ids $PRIVATE_SUBNETS
DB_PASS=$(python3 -c "import secrets;print(secrets.token_urlsafe(24))")
aws rds create-db-instance --db-instance-identifier arc8-db --engine postgres --engine-version 16 \
  --db-instance-class db.t4g.medium --allocated-storage 50 --storage-type gp3 --storage-encrypted \
  --master-username arc8admin --master-user-password "$DB_PASS" --db-name arc8_control \
  --db-subnet-group-name arc8-db --vpc-security-group-ids $DB_SG --multi-az \
  --backup-retention-period 7 --deletion-protection --no-publicly-accessible
aws elasticache create-cache-subnet-group --cache-subnet-group-name arc8-redis \
  --cache-subnet-group-description arc8 --subnet-ids $PRIVATE_SUBNETS
aws elasticache create-replication-group --replication-group-id arc8-redis --replication-group-description arc8 \
  --engine redis --cache-node-type cache.t4g.micro --num-cache-clusters 2 --automatic-failover-enabled \
  --transit-encryption-enabled --at-rest-encryption-enabled \
  --cache-subnet-group-name arc8-redis --security-group-ids $REDIS_SG
EFS_ID=$(aws efs create-file-system --encrypted --tags Key=Name,Value=arc8-data --query FileSystemId --output text)
sleep 20
for s in $PRIVATE_SUBNETS; do aws efs create-mount-target --file-system-id $EFS_ID --subnet-id $s --security-groups $EFS_SG; done
aws rds wait db-instance-available --db-instance-identifier arc8-db
DB_HOST=$(aws rds describe-db-instances --db-instance-identifier arc8-db --query 'DBInstances[0].Endpoint.Address' --output text)
REDIS_HOST=$(aws elasticache describe-replication-groups --replication-group-id arc8-redis --query 'ReplicationGroups[0].NodeGroups[0].PrimaryEndpoint.Address' --output text)

############ 6. Secrets (names must match the task definition) ############
put(){ aws secretsmanager create-secret --name "arc8/$1" --secret-string "$2" >/dev/null; }
put secret-key            "$(python3 -c 'import secrets;print(secrets.token_urlsafe(48))')"
put field-encryption-key  "$(python3 -c 'from cryptography.fernet import Fernet;print(Fernet.generate_key().decode())')"
put control-db-url        "postgresql+asyncpg://arc8admin:$DB_PASS@$DB_HOST:5432/arc8_control?ssl=require"
put tenant-db-url         "postgresql+asyncpg://arc8admin:$DB_PASS@$DB_HOST:5432/prominence_tenant?ssl=require"
put tenant-db-url-template "postgresql+asyncpg://arc8admin:$DB_PASS@$DB_HOST:5432/{tenant_key}?ssl=require"
put redis-url             "rediss://$REDIS_HOST:6379/0"
put anthropic-api-key     "<paste-your-key>"

############ 7. Cluster + ALB ############
aws ecs create-cluster --cluster-name $CLUSTER --settings name=containerInsights,value=enabled \
  --capacity-providers FARGATE FARGATE_SPOT
ALB_ARN=$(aws elbv2 create-load-balancer --name arc8-alb --subnets $PUBLIC_SUBNETS --security-groups $ALB_SG \
  --query 'LoadBalancers[0].LoadBalancerArn' --output text)
aws elbv2 modify-load-balancer-attributes --load-balancer-arn $ALB_ARN \
  --attributes Key=idle_timeout.timeout_seconds,Value=300      # nginx.conf used 300s read timeout for slow API calls
TG_BE=$(aws elbv2 create-target-group --name arc8-backend --protocol HTTP --port 8000 --vpc-id $VPC_ID \
  --target-type ip --health-check-path /health/live --query 'TargetGroups[0].TargetGroupArn' --output text)
TG_FE=$(aws elbv2 create-target-group --name arc8-frontend --protocol HTTP --port 3000 --vpc-id $VPC_ID \
  --target-type ip --health-check-path /healthz --query 'TargetGroups[0].TargetGroupArn' --output text)
LISTENER=$(aws elbv2 create-listener --load-balancer-arn $ALB_ARN --protocol HTTPS --port 443 \
  --certificates CertificateArn=$CERT_ARN --default-actions Type=forward,TargetGroupArn=$TG_FE \
  --query 'Listeners[0].ListenerArn' --output text)
aws elbv2 create-listener --load-balancer-arn $ALB_ARN --protocol HTTP --port 80 \
  --default-actions 'Type=redirect,RedirectConfig={Protocol=HTTPS,Port=443,StatusCode=HTTP_301}'
# Same routes the old nginx.conf proxied to the backend:
aws elbv2 create-rule --listener-arn $LISTENER --priority 10 \
  --conditions 'Field=path-pattern,Values=/api/*,/health/*,/overutilization/*,/member/*/costs,/member/*/risk' \
  --actions Type=forward,TargetGroupArn=$TG_BE

############ 8. Task definitions + services ############
# edit the <PLACEHOLDERS> in infra/aws/ecs/*.json first (ACCOUNT_ID, REGION, EFS_ID, DOCS_BUCKET, APP_DOMAIN)
aws ecs register-task-definition --cli-input-json file://infra/aws/ecs/backend-taskdef.json  >/dev/null
aws ecs register-task-definition --cli-input-json file://infra/aws/ecs/frontend-taskdef.json >/dev/null
NETCFG="awsvpcConfiguration={subnets=[${PRIVATE_SUBNETS// /,}],securityGroups=[$SVC_SG],assignPublicIp=DISABLED}"

# 8a. one-off: create the tenant DB + control tables BEFORE starting services
#     (backend/scripts/create_tenant_db.py must be in the image: rebuild/push the backend first)
BACKEND_TD=$(aws ecs describe-task-definition --task-definition arc8-backend --query 'taskDefinition.taskDefinitionArn' --output text)
aws ecs run-task --cluster $CLUSTER --launch-type FARGATE --task-definition $BACKEND_TD \
  --network-configuration "$NETCFG" --overrides \
  '{"containerOverrides":[{"name":"backend","command":["sh","-c","python scripts/create_tenant_db.py && python scripts/apply_control_ddl.py"]}]}'
# watch it:  aws logs tail /ecs/arc8-backend --follow     (task must exit 0 before continuing)

aws ecs create-service --cluster $CLUSTER --service-name arc8-backend --task-definition arc8-backend \
  --desired-count 2 --launch-type FARGATE --network-configuration "$NETCFG" --enable-execute-command \
  --health-check-grace-period-seconds 90 \
  --deployment-configuration "deploymentCircuitBreaker={enable=true,rollback=true},minimumHealthyPercent=100,maximumPercent=200" \
  --load-balancers targetGroupArn=$TG_BE,containerName=backend,containerPort=8000
aws ecs create-service --cluster $CLUSTER --service-name arc8-frontend --task-definition arc8-frontend \
  --desired-count 2 --launch-type FARGATE --network-configuration "$NETCFG" \
  --deployment-configuration "deploymentCircuitBreaker={enable=true,rollback=true},minimumHealthyPercent=100,maximumPercent=200" \
  --load-balancers targetGroupArn=$TG_FE,containerName=frontend,containerPort=3000

############ 9. DNS + seed (dev/test only) ############
# DNS stays in GoDaddy (no Route 53). Two records, both type CNAME:
#  1. ACM validation: name/value from  aws acm describe-certificate --certificate-arn $CERT_ARN
#     (add before deploy; the cert must be Issued before step 7 can create the HTTPS listener)
#  2. APP_DOMAIN -> ALB DNS name:  aws elbv2 describe-load-balancers --names arc8-alb --query 'LoadBalancers[0].DNSName' --output text
# Use a subdomain (app.example.com): GoDaddy cannot CNAME the bare domain. Never point an A record at ALB IPs, they change.
# Demo data (NOT for real PHI environments):
#   aws ecs execute-command --cluster arc8 --task <task-id> --container backend --interactive \
#     --command "python -m scripts.seed_prominence"

############ 10. Redeploy later ############
#   docker buildx build ... --push   then:
#   aws ecs update-service --cluster arc8 --service arc8-backend --force-new-deployment
