#!/usr/bin/env bash
# tf.sh - run Terraform for one Arc8 environment with the right state bucket and tfvars.
#
#   scripts/tf.sh bootstrap <env>          create the state bucket once (skipped if it exists)
#   scripts/tf.sh infra <env> plan|apply   edge, foundation, IAM (dev), data, health check
#   scripts/tf.sh app   <env> plan|apply [extra -var args]   services (normally via ecs-deploy.sh)
#   scripts/tf.sh infra <env> output       show outputs
#
# Uses whatever AWS credentials are active (your SSO profile, or the pipeline's OIDC role).
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

LAYER="${1:?bootstrap|infra|app}"; ENV="${2:?dev|test|uat|prod}"; shift 2
export AWS_REGION="${AWS_REGION:-us-east-2}"
ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"
case "$ENV" in
  dev)  EXPECT=624606539840 ;;  test) EXPECT=904883674541 ;;
  uat)  EXPECT=262370457331 ;;  prod) EXPECT=974992035495 ;;
  *) echo "unknown env $ENV"; exit 1 ;;
esac
[[ "$ACCOUNT" == "$EXPECT" ]] || { echo "Credentials are for $ACCOUNT, but $ENV is $EXPECT"; exit 1; }
STATE_BUCKET="arc8-${ENV}-tfstate-${ACCOUNT}"
export TF_IN_AUTOMATION=1 TF_INPUT=0

if [[ "$LAYER" == bootstrap ]]; then
  if aws s3api head-bucket --bucket "$STATE_BUCKET" 2>/dev/null; then
    echo "State bucket $STATE_BUCKET already exists"; exit 0
  fi
  cd terraform/bootstrap
  terraform init -input=false
  terraform apply -input=false -auto-approve -var "env=$ENV" -var "account_id=$ACCOUNT"
  rm -rf .terraform terraform.tfstate* # the bucket is the only thing here; nothing to keep
  exit 0
fi

DIR="terraform/$LAYER"
cd "$DIR"
terraform init -input=false -reconfigure \
  -backend-config="bucket=$STATE_BUCKET" \
  -backend-config="key=arc8/$ENV/$LAYER.tfstate" \
  -backend-config="region=$AWS_REGION" \
  -backend-config="encrypt=true" \
  -backend-config="use_lockfile=true" >/dev/null

ACTION="${1:-plan}"; shift || true
VARS=(-var-file="envs/$ENV.tfvars")
[[ "$LAYER" == app ]] && VARS+=(-var "state_bucket=$STATE_BUCKET")

case "$ACTION" in
  plan)   terraform plan -input=false "${VARS[@]}" "$@" ;;
  apply)  if [[ $# -ge 1 && -f "$1" ]]; then terraform apply -input=false -auto-approve "$@"   # saved plan
          else terraform apply -input=false -auto-approve "${VARS[@]}" "$@"; fi ;;
  output) terraform output "$@" ;;
  *)      terraform "$ACTION" "$@" ;;
esac
