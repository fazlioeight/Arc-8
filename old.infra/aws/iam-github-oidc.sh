#!/usr/bin/env bash
# One-time: let GitHub Actions assume an AWS role via OIDC (no stored AWS keys).
# Run once per AWS account; create one role per environment (dev, prod).
set -euo pipefail
GH_ORG_REPO="your-org/Arc8-platform-development"   # owner/repo
ENVIRONMENT="dev"                                   # GitHub Environment name: dev | prod
AWS_REGION=us-east-2
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
ROLE=arc8-github-deploy-$ENVIRONMENT

aws iam create-open-id-connect-provider --url https://token.actions.githubusercontent.com \
  --client-id-list sts.amazonaws.com 2>/dev/null || echo "OIDC provider already exists"

cat > /tmp/gh-trust.json <<JSON
{"Version":"2012-10-17","Statement":[{
  "Effect":"Allow",
  "Principal":{"Federated":"arn:aws:iam::$ACCOUNT_ID:oidc-provider/token.actions.githubusercontent.com"},
  "Action":"sts:AssumeRoleWithWebIdentity",
  "Condition":{
    "StringEquals":{"token.actions.githubusercontent.com:aud":"sts.amazonaws.com"},
    "StringLike":{"token.actions.githubusercontent.com:sub":"repo:$GH_ORG_REPO:environment:$ENVIRONMENT"}}}]}
JSON
aws iam create-role --role-name $ROLE --assume-role-policy-document file:///tmp/gh-trust.json

aws iam put-role-policy --role-name $ROLE --policy-name deploy --policy-document "{
 \"Version\":\"2012-10-17\",\"Statement\":[
  {\"Sid\":\"EcrAuth\",\"Effect\":\"Allow\",\"Action\":\"ecr:GetAuthorizationToken\",\"Resource\":\"*\"},
  {\"Sid\":\"EcrPush\",\"Effect\":\"Allow\",\"Action\":[\"ecr:BatchCheckLayerAvailability\",\"ecr:InitiateLayerUpload\",\"ecr:UploadLayerPart\",\"ecr:CompleteLayerUpload\",\"ecr:PutImage\",\"ecr:BatchGetImage\",\"ecr:DescribeImageScanFindings\",\"ecr:DescribeImages\"],
   \"Resource\":[\"arn:aws:ecr:$AWS_REGION:$ACCOUNT_ID:repository/arc8-backend\",\"arn:aws:ecr:$AWS_REGION:$ACCOUNT_ID:repository/arc8-frontend\"]},
  {\"Sid\":\"EcsDeploy\",\"Effect\":\"Allow\",\"Action\":[\"ecs:RegisterTaskDefinition\",\"ecs:DescribeTaskDefinition\",\"ecs:RunTask\",\"ecs:DescribeTasks\",\"ecs:UpdateService\",\"ecs:DescribeServices\"],\"Resource\":\"*\"},
  {\"Sid\":\"PassTaskRoles\",\"Effect\":\"Allow\",\"Action\":\"iam:PassRole\",
   \"Resource\":[\"arn:aws:iam::$ACCOUNT_ID:role/arc8-task-execution-role\",\"arn:aws:iam::$ACCOUNT_ID:role/arc8-task-role\"],
   \"Condition\":{\"StringEquals\":{\"iam:PassedToService\":\"ecs-tasks.amazonaws.com\"}}}
 ]}"
echo "Set GitHub Environment '$ENVIRONMENT' variable AWS_ROLE_ARN=arn:aws:iam::$ACCOUNT_ID:role/$ROLE"
echo "Tip: the OIDC sub is 'environment:$ENVIRONMENT' because the jobs declare an environment."
