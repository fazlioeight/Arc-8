#!/usr/bin/env bash
# deploy-dev.sh - build both images, push them to the DEV account's ECR, then run
# ecs-deploy.sh. The normal path for dev is the pipeline (push to the dev branch);
# use this for a quick deploy from your own machine with your SSO session and Docker.
#
#   aws sso login --sso-session altdigital && export AWS_PROFILE=arc8-dev
#   ./scripts/deploy-dev.sh                                  # build, push, migrate, roll out
#   SKIP_BUILD=1 IMAGE_TAG=<sha> ./scripts/deploy-dev.sh     # redeploy an image already in ECR
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

export AWS_REGION="${AWS_REGION:-us-east-2}"
ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"
[[ "$ACCOUNT" == "624606539840" ]] || { echo "Not the dev account ($ACCOUNT). Set AWS_PROFILE=arc8-dev."; exit 1; }

export ENV=dev
export IMAGE_TAG="${IMAGE_TAG:-$(git rev-parse HEAD)}"
[[ -z "${SKIP_BUILD:-}" ]] && ./scripts/build-push.sh
export SMOKE_URL="${SMOKE_URL:-}"   # set to https://dev.arc8-mvp.site/health/ready after the cutover
exec ./scripts/ecs-deploy.sh
