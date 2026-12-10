#!/usr/bin/env bash
set -euo pipefail

# The restricted SSH account passes its entire original command as one argument.
request=${1-}
if [[ ! "$request" =~ ^deploy[[:space:]](sha256:[a-f0-9]{64})[[:space:]]([[:alnum:]][[:alnum:]-]{0,99})$ ]]; then
    printf 'Invalid deployment request.\n' >&2
    exit 2
fi
digest=${BASH_REMATCH[1]}
registry_user=${BASH_REMATCH[2]}
image="ghcr.io/falo-enterprise/resumax-backend@$digest"
current=resumax-backend
previous=resumax-backend-previous
config=/home/ubuntu/resumax-config/backend.env
volume=resumax-uploads
health_url=http://127.0.0.1:3001/health

exec 9>/run/lock/resumax-deploy.lock
flock 9
test -f "$config"
docker volume inspect "$volume" >/dev/null
original_id=$(docker container inspect --format '{{.Id}}' "$current")

umask 077
registry_config=$(mktemp -d)
switched=false
healthy=false
cleanup() {
    local status=$?
    trap - EXIT
    rm -f -- "$registry_config/config.json" || true
    rmdir -- "$registry_config" || true

    if [[ "$switched" == true && "$healthy" == false ]]; then
        printf 'Restoring the previous backend container.\n' >&2
        if docker container inspect "$current" >/dev/null 2>&1; then
            docker container rm --force "$current" >/dev/null || exit 1
        fi
        docker container rename "$previous" "$current" || exit 1
        docker container start "$current" >/dev/null || exit 1
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

# The workflow token is short-lived and is only used for this registry pull.
docker --config "$registry_config" login ghcr.io --username "$registry_user" --password-stdin >/dev/null
docker --config "$registry_config" pull "$image" >/dev/null
docker --config "$registry_config" logout ghcr.io >/dev/null
docker run --rm --network none --entrypoint sh "$image" -c \
    'test -s /app/apps/backend/dist/server.js && test -x /usr/bin/chromium'

running_release=$(docker container inspect --format '{{index .Config.Labels "io.resumax.release"}}' "$original_id")
if [[ "$running_release" == "$digest" ]] && curl -fsS --max-time 3 "$health_url" >/dev/null; then
    printf 'Oracle is already running this backend release.\n'
    exit 0
fi

if docker container inspect "$previous" >/dev/null 2>&1; then
    # Fails safely if the reserved rollback name is held by a running container.
    docker container rm "$previous" >/dev/null
fi

# Rename before stopping so the original can be recovered even if its stop fails.
docker container rename "$original_id" "$previous"
switched=true
docker container stop --time 10 "$previous" >/dev/null
docker run --detach --name "$current" --restart unless-stopped \
    --publish 127.0.0.1:3001:3001 \
    --mount "type=bind,source=$config,target=/app/apps/backend/.env,readonly" \
    --mount "type=volume,source=$volume,target=/app/apps/backend/uploads" \
    --label "io.resumax.release=$digest" \
    "$image" >/dev/null

for attempt in {1..20}; do
    if curl -fsS --max-time 3 "$health_url" 2>/dev/null | jq -e '.status == "ok"' >/dev/null; then
        healthy=true
        printf 'Oracle backend is healthy.\n'
        exit 0
    fi
    sleep 2
done
printf 'The replacement backend did not pass its health check.\n' >&2
exit 1
