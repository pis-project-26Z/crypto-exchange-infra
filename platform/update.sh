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

REPO_URL=https://github.com/pis-project-26Z/crypto-exchange-infra

# Old → new for the images the platform Dockerfiles build from; compose images are compared by scripts/report.sh
base_image_changes() {
    git diff "$1" HEAD -- platform/Dockerfile platform/Dockerfile.agent | awk '
        /^[-+]/ && !/^(---|\+\+\+)/ {
            sign = substr($0, 1, 1)
            n = split(substr($0, 2), word, /[ =]+/)
            for (i = 2; i <= n; i++) {
                if ((word[i - 1] != "FROM" && word[i - 1] != "--from") || word[i] !~ /:/) continue
                repo = word[i]; sub(/:[^:\/]*$/, "", repo)
                tag = substr(word[i], length(repo) + 2)
                if (sign == "-") old[repo] = tag; else new[repo] = tag
            }
        }
        END { for (repo in new) if ((repo in old) && old[repo] != new[repo]) print "• " repo ": " old[repo] " → " new[repo] " (base image)" }'
}

report() {
    local status=$1 title=$2 link extra
    extra=$(mktemp)
    if [ -n "$applied" ]; then
        link="$REPO_URL/compare/$applied...$target"
        base_image_changes "$applied" > "$extra"
        git log --format='↳ %s' "$applied..HEAD" -- platform/ | head -5 >> "$extra"
    else
        link="$REPO_URL/commit/$target"
    fi
    scripts/report.sh send "$before" "$status" "$title" "$link" "$extra" || true
    rm -f "$extra"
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
# Repository scans run every minute, right when cron starts; they are not builds, so they do not count
queued=$(jenkins_api queue | python3 -c '
import json, sys
items = json.load(sys.stdin)["items"]
print(sum(1 for i in items if not i["task"]["_class"].endswith(("MultiBranchProject", "OrganizationFolder"))))')
if [ "$busy" != 0 ] || [ "$queued" != 0 ]; then
    log "Jenkins is busy ($busy running, $queued queued), trying again later"
    exit 0
fi

log "Applying platform at $target"
before=$(mktemp)
trap 'rm -f "$before"' EXIT
scripts/report.sh snapshot devops > "$before"
if ! docker compose --file platform/compose.yaml up --detach --build --remove-orphans; then
    echo "$target" > .platform-failed
    report failed "Platform update ${applied:-(first)} → $target failed: docker compose up (log: ~/platform-update.log on the VM)"
    exit 1
fi

for attempt in $(seq 1 60); do
    if curl -sf -o /dev/null http://127.0.0.1:8080/login && curl -sf -o /dev/null http://127.0.0.1:8081/service/rest/v1/status; then
        echo "$target" > .platform-applied
        report ok "Platform updated: ${applied:-(first)} → $target"
        exit 0
    fi
    sleep 5
done

echo "$target" > .platform-failed
report failed "Platform update ${applied:-(first)} → $target: Jenkins or Nexus did not come back within 5 minutes"
exit 1
