#!/usr/bin/env bash
# ecs-deploy.sh - one deploy of Arc8 to an environment whose infra root is applied.
# Used by the pipeline and by deploy-dev.sh. Images tagged $IMAGE_TAG must already be
# in this account's ECR.
#
#   1. Terraform app root, migration task definition only (services keep serving)
#      - first deploy: whole app root with both services at desired 0
#   2. run the one-off migration task; stop if it does not exit 0
#   3. Terraform app root, everything, services on the new image (circuit breaker rolls back)
#   4. verify rollout, target health, optional smoke URL
#
#   ENV=dev IMAGE_TAG=<sha> ./scripts/ecs-deploy.sh
# Optional: SMOKE=true (checks https://<host_name>/health/ready) or SMOKE_URL=<url>
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
: "${ENV:?}" "${IMAGE_TAG:?}"
export AWS_REGION="${AWS_REGION:-us-east-2}"
TF=./scripts/tf.sh
log() { printf '\n==> %s\n' "$*"; }
out() { $TF app "$ENV" output -raw "$1" 2>/dev/null || true; }

# ---------------------------------------------------------------- 1. migration task definition
CURRENT_TAG="$(out service_image_tag)"
if [[ -n "$CURRENT_TAG" && "$CURRENT_TAG" != *[[:space:]]* ]]; then
  log "$ENV is serving $CURRENT_TAG. Updating the migration task definition only."
  $TF app "$ENV" apply \
    -target=aws_ecs_task_definition.migration \
    -var "service_image_tag=$CURRENT_TAG" -var "migration_image_tag=$IMAGE_TAG"
else
  log "First deploy of $ENV: creating the app layer with services at 0 until the database is migrated."
  $TF app "$ENV" apply \
    -var "service_image_tag=$IMAGE_TAG" -var "migration_image_tag=$IMAGE_TAG" \
    -var "frontend_desired_count=0" -var "backend_desired_count=0"
fi

# ---------------------------------------------------------------- 2. run the migration
CLUSTER="$(out cluster_name)"
MIGRATION_TD="$(out migration_task_definition_arn)"
MIGRATION_SG="$(out migration_security_group_id)"
SUBNETS="$($TF app "$ENV" output -json private_subnet_ids | tr -d '[:space:]' | tr -d '[]')"
log "Running migration $MIGRATION_TD"
TASK_ARN="$(aws ecs run-task --cluster "$CLUSTER" --task-definition "$MIGRATION_TD" \
  --capacity-provider-strategy capacityProvider=FARGATE,weight=1 \
  --network-configuration "awsvpcConfiguration={subnets=[${SUBNETS}],securityGroups=[\"${MIGRATION_SG}\"],assignPublicIp=DISABLED}" \
  --started-by "deploy-${IMAGE_TAG:0:12}" --propagate-tags TASK_DEFINITION \
  --query 'tasks[0].taskArn' --output text)"
[[ -n "$TASK_ARN" && "$TASK_ARN" != "None" ]] || { echo "Migration task did not start"; exit 1; }
aws ecs wait tasks-stopped --cluster "$CLUSTER" --tasks "$TASK_ARN"
EXIT_CODE="$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$TASK_ARN" \
  --query "tasks[0].containers[?name=='migration'].exitCode | [0]" --output text)"
if [[ "$EXIT_CODE" != "0" ]]; then
  REASON="$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$TASK_ARN" --query 'tasks[0].stoppedReason' --output text)"
  echo "Migration failed (exit $EXIT_CODE, $REASON). The old revision keeps serving."
  echo "Logs: aws logs tail arc8-${ENV}/migration --since 30m"
  exit 1
fi
log "Migration finished with exit 0"

# ---------------------------------------------------------------- 3. roll the services
log "Rolling services to $IMAGE_TAG (Terraform waits for steady state)"
$TF app "$ENV" apply -var "service_image_tag=$IMAGE_TAG" -var "migration_image_tag=$IMAGE_TAG"

# ---------------------------------------------------------------- 4. verify
log "Verifying"
for key in frontend_service backend_service; do
  SVC="$(out "$key")"
  STATE="$(aws ecs describe-services --cluster "$CLUSTER" --services "$SVC" \
    --query "services[0].deployments[?status=='PRIMARY'].rolloutState | [0]" --output text)"
  TD="$(aws ecs describe-services --cluster "$CLUSTER" --services "$SVC" --query 'services[0].taskDefinition' --output text)"
  echo "$SVC: rollout $STATE, running ${TD##*/}"
  [[ "$STATE" == "COMPLETED" ]] || { echo "$SVC rollout is $STATE"; exit 1; }
done
for key in frontend_target_group_arn backend_target_group_arn; do
  TG="$(out "$key")"
  TOTAL="$(aws elbv2 describe-target-health --target-group-arn "$TG" --query 'length(TargetHealthDescriptions)' --output text)"
  BAD="$(aws elbv2 describe-target-health --target-group-arn "$TG" \
    --query "length(TargetHealthDescriptions[?TargetHealth.State!='healthy'])" --output text)"
  echo "${key%_arn}: $((TOTAL-BAD))/$TOTAL healthy"
  [[ "$BAD" == "0" && "$TOTAL" != "0" ]] || { echo "Unhealthy targets in ${key%_arn}"; exit 1; }
done
[[ "${SMOKE:-}" == true && -z "${SMOKE_URL:-}" ]] && SMOKE_URL="https://$(out host_name)/health/ready"
if [[ -n "${SMOKE_URL:-}" ]]; then
  CODE=000
  for i in 1 2 3 4 5; do
    CODE="$(curl -s -o /dev/null -m 10 -w '%{http_code}' "$SMOKE_URL" || true)"
    [[ "$CODE" == "200" ]] && { echo "Smoke test $SMOKE_URL -> 200"; break; }
    echo "Smoke test attempt $i -> $CODE"; sleep 10
  done
  [[ "$CODE" == "200" ]] || { echo "Smoke test failed"; exit 1; }
fi
log "Live: $ENV is serving $IMAGE_TAG"
