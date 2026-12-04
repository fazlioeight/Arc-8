#!/usr/bin/env bash
# build-push.sh - build frontend and backend images, push to this account's ECR as
# arc8-<app>:$IMAGE_TAG, mirror the Valkey sidecar image once (dev/test), and block on
# critical scan findings. Used by the pipeline and by deploy-dev.sh.
#
# Env: IMAGE_TAG (default HEAD sha)  CPU_ARCH X86_64|ARM64  FRONTEND_DIR (frontend)  BACKEND_DIR (backend)
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

export AWS_REGION="${AWS_REGION:-us-east-2}"
ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"
REGISTRY="${ACCOUNT}.dkr.ecr.${AWS_REGION}.amazonaws.com"
IMAGE_TAG="${IMAGE_TAG:-$(git rev-parse HEAD)}"
CPU_ARCH="${CPU_ARCH:-X86_64}"
PLATFORM=$([[ "$CPU_ARCH" == "ARM64" ]] && echo linux/arm64 || echo linux/amd64)
FRONTEND_DIR="${FRONTEND_DIR:-frontend}"
BACKEND_DIR="${BACKEND_DIR:-backend}"

[[ -z "$(git status --porcelain)" ]] || echo "Warning: uncommitted changes are included in the image tagged $IMAGE_TAG"
aws ecr get-login-password | docker login --username AWS --password-stdin "$REGISTRY"

# Valkey sidecar (dev and test only; repo exists only there). Mirrored once so tasks need no Docker Hub.
if aws ecr describe-repositories --repository-names arc8-valkey >/dev/null 2>&1 &&
   ! aws ecr describe-images --repository-name arc8-valkey --image-ids imageTag=8-alpine >/dev/null 2>&1; then
  docker pull --platform "$PLATFORM" valkey/valkey:8-alpine
  docker tag valkey/valkey:8-alpine "$REGISTRY/arc8-valkey:8-alpine"
  docker push "$REGISTRY/arc8-valkey:8-alpine"
fi

for app in backend frontend; do
  if aws ecr describe-images --repository-name "arc8-$app" --image-ids imageTag="$IMAGE_TAG" >/dev/null 2>&1; then
    echo "==> arc8-$app:$IMAGE_TAG already in ECR (tags are immutable) - skipping build"; continue
  fi
  dir=$([[ $app == backend ]] && echo "$BACKEND_DIR" || echo "$FRONTEND_DIR")
  echo "==> building arc8-$app:$IMAGE_TAG ($PLATFORM) from $dir/"
  docker build --platform "$PLATFORM" -t "$REGISTRY/arc8-$app:$IMAGE_TAG" "$dir"
  docker push "$REGISTRY/arc8-$app:$IMAGE_TAG"
done

for app in backend frontend; do
  aws ecr wait image-scan-complete --repository-name "arc8-$app" --image-id imageTag="$IMAGE_TAG" || true
  CRIT="$(aws ecr describe-image-scan-findings --repository-name "arc8-$app" --image-id imageTag="$IMAGE_TAG" \
    --query 'imageScanFindings.findingSeverityCounts.CRITICAL' --output text 2>/dev/null || echo None)"
  [[ "$CRIT" == "None" || "$CRIT" == "0" ]] || { echo "arc8-$app has $CRIT critical findings - blocked"; exit 1; }
done
echo "Images ready: arc8-frontend:$IMAGE_TAG arc8-backend:$IMAGE_TAG"
