#!/usr/bin/env bash
# Applies platform/ (Jenkins, its agent, Nexus) from main. Runs from cron on the VM every few minutes:
# Jenkins cannot redeploy itself from its own build, so the VM pulls this repository instead.
set -euo pipefail
export PATH=/usr/local/bin:/usr/bin:/bin

cd "$(dirname "$0")/.."
exec 9>/tmp/platform-update.lock
flock --nonblock 9 || exit 0

set -a
. platform/.env
set +a

log() { echo "$(date '+%F %T') $*"; }

notify() {
    log "$1"
    [ -n "${DISCORD_WEBHOOK_URL:-}" ] || return 0
    curl -s -o /dev/null -H 'Content-Type: application/json' -d "{\"content\": \"$1\"}" "$DISCORD_WEBHOOK_URL" || true
}

jenkins_api() {
    curl -sf -u "$JENKINS_API_USER:$JENKINS_API_TOKEN" "http://127.0.0.1:8080/$1/api/json"
}

git fetch --quiet origin main
git merge --quiet --ff-only origin/main
target=$(git rev-parse --short HEAD)
applied=$(cat .platform-applied 2>/dev/null || true)

[ "$target" != "$applied" ] || exit 0
# A failed version is not retried every few minutes; the next commit gets a new try
[ "$target" != "$(cat .platform-failed 2>/dev/null || true)" ] || exit 0

if [ -n "$applied" ] && git diff --quiet "$applied" HEAD -- platform/; then
    echo "$target" > .platform-applied
    exit 0
fi

# Restarting Jenkins or its agent kills running builds, so wait until it is idle
busy=$(jenkins_api computer | python3 -c 'import json,sys; print(json.load(sys.stdin)["busyExecutors"])')
queued=$(jenkins_api queue | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["items"]))')
if [ "$busy" != 0 ] || [ "$queued" != 0 ]; then
    log "Jenkins is busy ($busy running, $queued queued), trying again later"
    exit 0
fi

log "Applying platform at $target"
if ! docker compose --file platform/compose.yaml up --detach --build --remove-orphans; then
    echo "$target" > .platform-failed
    notify "Platform update to $target failed: docker compose up. See ~/platform-update.log on the VM."
    exit 1
fi

for attempt in $(seq 1 60); do
    if curl -sf -o /dev/null http://127.0.0.1:8080/login && curl -sf -o /dev/null http://127.0.0.1:8081/service/rest/v1/status; then
        echo "$target" > .platform-applied
        notify "Platform updated to $target (Jenkins, agent, Nexus)."
        exit 0
    fi
    sleep 5
done

echo "$target" > .platform-failed
notify "Platform update to $target: Jenkins or Nexus did not come back within 5 minutes."
exit 1
