#!/usr/bin/env bash
# deploy-backend.sh <image-tag>
#
# Runs ON the app EC2 instance (Jenkins triggers it through AWS SSM).
# <image-tag> is the 7-char git SHA the images were built from, so the compose
# file checked out here always matches the images being deployed.
#
# Rollback = run this again with an older tag. Migrations are forward-only, so
# write migrations that stay compatible with the previous release.

set -euo pipefail

TAG="${1:?usage: deploy-backend.sh <image-tag>}"
REPO_DIR=/opt/bolorder/repo
LOG_FILE=/opt/bolorder/deploy-history.log

export AWS_REGION="${AWS_REGION:-ap-south-1}"
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
export ECR_REGISTRY="${ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"
export IMAGE_TAG="$TAG"

COMPOSE=(docker compose -f "$REPO_DIR/deploy/docker-compose.prod.yml")

echo "==> [1/6] Checking out deploy config for ${TAG}"
git -C "$REPO_DIR" fetch --quiet origin
git -C "$REPO_DIR" checkout --quiet --detach "$TAG"

echo "==> [2/6] Logging in to ECR and pulling images"
aws ecr get-login-password --region "$AWS_REGION" \
  | docker login --username AWS --password-stdin "$ECR_REGISTRY"
"${COMPOSE[@]}" pull ms1 ms2 migrate

echo "==> [3/6] Running database migrations"
"${COMPOSE[@]}" --profile tools run --rm migrate

echo "==> [4/6] Starting services"
"${COMPOSE[@]}" up -d --remove-orphans ms2 ms1

echo "==> [5/6] Waiting for ms2 (first boot downloads the Whisper model, so this can take minutes)"
ms2_ok=0
for i in $(seq 1 60); do
  if "${COMPOSE[@]}" exec -T ms1 wget -qO- http://ms2:8000/api/v1/health >/dev/null 2>&1; then
    ms2_ok=1
    break
  fi
  sleep 10
done
if [ "$ms2_ok" -ne 1 ]; then
  echo "ms2 never became healthy. Last logs:"
  "${COMPOSE[@]}" logs --tail=100 ms2
  exit 1
fi

echo "==> [6/6] Checking ms1 and the AI-service link"
curl -fsS http://127.0.0.1:3000/api/health >/dev/null
curl -fsS http://127.0.0.1:3000/api/health/ai >/dev/null

echo "$(date -u +%FT%TZ) deployed ${TAG}" >> "$LOG_FILE"
docker image prune -f >/dev/null
echo "==> Backend deployed: ${TAG}"
