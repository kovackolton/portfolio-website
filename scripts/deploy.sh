#!/usr/bin/env bash
# Invoked as root through GCP OS Login/IAP. Receives an ephemeral GHCR token on stdin.
set -Eeuo pipefail
umask 077

if [[ $# != 5 || $EUID != 0 ]]; then
  echo 'Usage (as root): deploy.sh DEPLOY_PATH COMPOSE_PROJECT API_IMAGE WEB_IMAGE GHCR_USER' >&2
  exit 1
fi
export DEPLOY_PATH="$1" COMPOSE_PROJECT_NAME="$2" API_IMAGE="$3" WEB_IMAGE="$4"
registry_user="$5"
[[ "$DEPLOY_PATH" =~ ^/[a-zA-Z0-9_./-]+$ && "$DEPLOY_PATH" != / && "$DEPLOY_PATH" != *..* ]]
[[ "$COMPOSE_PROJECT_NAME" =~ ^[a-z0-9][a-z0-9_-]*$ ]]
for image in "$API_IMAGE" "$WEB_IMAGE"; do
  [[ "$image" =~ ^ghcr\.io/[a-z0-9._/-]+@sha256:[a-f0-9]{64}$ ]]
done
[[ -d "$DEPLOY_PATH" && -f "$DEPLOY_PATH/.env" && -f "$DEPLOY_PATH/Caddyfile" ]] || {
  echo 'DEPLOY_PATH must contain the existing production .env and Caddyfile.' >&2; exit 1;
}

# Serialize manual and automated deployments on this VM as well as in Actions.
exec 9>/var/lock/portfolio-deploy.lock
flock -w 300 9
release_source="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd -- "$DEPLOY_PATH"
install -d -m 700 .deploy
registry_config="$(mktemp -d /tmp/portfolio-registry.XXXXXXXX)"
trap 'rm -rf -- "$registry_config"' EXIT

docker --config "$registry_config" login ghcr.io --username "$registry_user" --password-stdin

# Never overwrite the user's .env, Caddyfile, or existing source-based Compose files.
if [[ -f compose.production.yml ]]; then
  cp compose.production.yml .deploy/previous-compose.yml
else
  cp "$release_source/compose.production.yml" .deploy/previous-compose.yml
fi
install -m 600 "$release_source/compose.production.yml" compose.production.yml
compose=(docker --config "$registry_config" compose --project-name "$COMPOSE_PROJECT_NAME" --env-file .env -f compose.production.yml)
"${compose[@]}" config --quiet

# Snapshot actually running images, including first migration from local builds.
previous_api="$(docker ps -aq --filter "label=com.docker.compose.project=$COMPOSE_PROJECT_NAME" --filter label=com.docker.compose.service=api | head -n 1)"
previous_web="$(docker ps -aq --filter "label=com.docker.compose.project=$COMPOSE_PROJECT_NAME" --filter label=com.docker.compose.service=web | head -n 1)"
if [[ -n "$previous_api" && -n "$previous_web" ]]; then
  printf 'DEPLOY_PATH=%s\nAPI_IMAGE=%s\nWEB_IMAGE=%s\n' "$DEPLOY_PATH" \
    "$(docker inspect --format '{{.Image}}' "$previous_api")" \
    "$(docker inspect --format '{{.Image}}' "$previous_web")" > .deploy/previous.env
fi

# Download both application images before changing any running application container.
"${compose[@]}" pull api web
"${compose[@]}" up -d --no-build --pull never --wait --wait-timeout 180
"${compose[@]}" exec -T web node -e \
  "fetch('http://127.0.0.1:3000/api/health').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"
"${compose[@]}" exec -T caddy caddy validate --config /etc/caddy/Caddyfile

printf 'DEPLOY_PATH=%s\nAPI_IMAGE=%s\nWEB_IMAGE=%s\n' "$DEPLOY_PATH" "$API_IMAGE" "$WEB_IMAGE" > .deploy/current.env
echo 'Deployment passed: API dependencies, frontend, frontend API proxy, and Caddy configuration.'
echo 'Previous application images are retained for manual rollback; no volumes or images were deleted.'
