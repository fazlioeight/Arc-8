#!/usr/bin/env bash
# EKS + Fargate bootstrap. Reference script - run section by section.
set -euo pipefail
CLUSTER=arc8; REGION=us-east-2; VPC_ID=vpc-xxxxxxxx
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)

# 1. cluster (see infra/aws/eks/cluster.yaml)
eksctl create cluster -f infra/aws/eks/cluster.yaml

# 2. CoreDNS is scheduled for EC2 by default; with Fargate-only it must be restarted so Fargate picks it up
kubectl -n kube-system rollout restart deployment coredns

# 3. AWS Load Balancer Controller (creates the ALB from the Ingress)
curl -fsSLo /tmp/alb-policy.json \
  https://raw.githubusercontent.com/kubernetes-sigs/aws-load-balancer-controller/main/docs/install/iam_policy.json
aws iam create-policy --policy-name AWSLoadBalancerControllerIAMPolicy --policy-document file:///tmp/alb-policy.json
eksctl create iamserviceaccount --cluster $CLUSTER --namespace kube-system --name aws-load-balancer-controller \
  --attach-policy-arn arn:aws:iam::$ACCOUNT_ID:policy/AWSLoadBalancerControllerIAMPolicy --approve
helm repo add eks https://aws.github.io/eks-charts && helm repo update
helm install aws-load-balancer-controller eks/aws-load-balancer-controller -n kube-system \
  --set clusterName=$CLUSTER --set region=$REGION --set vpcId=$VPC_ID \
  --set serviceAccount.create=false --set serviceAccount.name=aws-load-balancer-controller \
  --set replicaCount=1          # 1 replica = one fewer Fargate pod to pay for

# 4. IRSA role for the app (S3 docs bucket) - reuse the policy from infra/aws/ecs/deploy-ecs.sh step 3
eksctl create iamserviceaccount --cluster $CLUSTER --namespace arc8 --name arc8-backend \
  --attach-policy-arn arn:aws:iam::$ACCOUNT_ID:policy/arc8-app-policy --approve

# 5. secrets: simplest = native Secret (below). Better = External Secrets / Secrets Store CSI ("ASCP")
#    from AWS Secrets Manager (note: the CSI driver is a DaemonSet and does NOT run on Fargate;
#    use External Secrets Operator instead).
kubectl create namespace arc8 --dry-run=client -o yaml | kubectl apply -f -
kubectl -n arc8 create secret generic arc8-secrets \
  --from-literal=SECRET_KEY="$(python3 -c 'import secrets;print(secrets.token_urlsafe(48))')" \
  --from-literal=FIELD_ENCRYPTION_KEY="$(python3 -c 'from cryptography.fernet import Fernet;print(Fernet.generate_key().decode())')" \
  --from-literal=CONTROL_DATABASE_URL="postgresql+asyncpg://arc8admin:<pw>@<rds-host>:5432/arc8_control?ssl=require" \
  --from-literal=DEFAULT_TENANT_DATABASE_URL="postgresql+asyncpg://arc8admin:<pw>@<rds-host>:5432/prominence_tenant?ssl=require" \
  --from-literal=TENANT_DATABASE_URL_TEMPLATE="postgresql+asyncpg://arc8admin:<pw>@<rds-host>:5432/{tenant_key}?ssl=require" \
  --from-literal=REDIS_URL="rediss://<redis-host>:6379/0" \
  --from-literal=ANTHROPIC_API_KEY="<key>"

# 6. deploy the app
kubectl apply -f infra/aws/eks/arc8.yaml
kubectl -n arc8 get pods -w        # Fargate pods take ~60-90s to start (a micro-VM is created per pod)
kubectl -n arc8 get ingress        # ALB DNS name appears here -> CNAME in GoDaddy
