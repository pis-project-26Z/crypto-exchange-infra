#!/bin/sh
# Reports on Discord what a deployment changed, by comparing the compose containers before and after it.
# Plain sh with awk and wget/curl, so it also runs in the docker:cli image the infrastructure pipeline uses.
#
#   report.sh snapshot [PROJECT] > FILE         remember the running containers (of one compose project)
#   report.sh send FILE STATUS TITLE [LINK] [EXTRA_FILE]
#       STATUS ok: sends only when a container changed; failed: always sends
#       EXTRA_FILE: more lines for the message, e.g. base image changes
set -eu

snapshot() {
    filter=label=com.docker.compose.project${1:+=$1}
    docker ps --filter "$filter" --format '{{.Names}}	{{.Image}}	{{.ID}}' | sort
}

# Prints one line per change: image changes first, then restarted, started and stopped containers
changes() {
    awk -F '\t' '
        /^#/ { next }
        NR == FNR { image[$1] = $2; id[$1] = $3; next }
        {
            seen[$1] = 1
            if (!($1 in image)) { started = started sep(started) $1; next }
            if (image[$1] != $2) {
                old = image[$1]; new = $2
                oldRepo = old; sub(/:[^:\/]*$/, "", oldRepo)
                newRepo = new; sub(/:[^:\/]*$/, "", newRepo)
                if (oldRepo == newRepo) {
                    oldTag = substr(old, length(oldRepo) + 2); newTag = substr(new, length(newRepo) + 2)
                    print "• " $1 ": " oldTag " → " newTag
                } else {
                    print "• " $1 ": " old " → " new
                }
            } else if (id[$1] != $3) {
                restarted = restarted sep(restarted) $1
            }
        }
        END {
            for (name in image) if (!(name in seen)) stopped = stopped sep(stopped) name
            if (restarted != "") print "Restarted: " restarted
            if (started != "") print "Started: " started
            if (stopped != "") print "Stopped: " stopped
        }
        function sep(list) { return list == "" ? "" : ", " }
    ' "$1" -
}

json_string() {
    awk 'BEGIN { ORS = "" } { gsub(/\\/, "\\\\\\\\"); gsub(/"/, "\\\""); gsub(/\t/, " "); if (NR > 1) print "\\n"; print }'
}

post() {
    [ -n "${DISCORD_WEBHOOK_URL:-}" ] || return 0
    body="{\"content\": \"$(printf '%s\n' "$1" | json_string)\"}"
    if command -v curl >/dev/null; then
        curl -s -o /dev/null -H 'Content-Type: application/json' -d "$body" "$DISCORD_WEBHOOK_URL" || true
    else
        wget -q -O /dev/null --header 'Content-Type: application/json' --post-data "$body" "$DISCORD_WEBHOOK_URL" || true
    fi
}

send() {
    before=$1 status=$2 title=$3 link=${4:-} extra=${5:-}
    project=$(sed -n '1s/^# project=//p' "$before")
    found=$(snapshot "$project" | changes "$before")
    [ -z "$extra" ] || [ ! -s "$extra" ] || found=$(printf '%s\n%s' "$(cat "$extra")" "$found")
    if [ "$status" = ok ]; then
        [ -n "$found" ] || return 0
        message="✅ $title"
    else
        message="❌ $title"
    fi
    [ -z "$found" ] || message=$(printf '%s\n%s' "$message" "$found")
    [ -z "$link" ] || message=$(printf '%s\n%s' "$message" "$link")
    printf '%s\n' "$message"
    post "$message"
}

case "${1:-}" in
    snapshot)
        echo "# project=${2:-}"
        snapshot "${2:-}"
        ;;
    send)
        shift
        send "$@"
        ;;
    *)
        echo "usage: $0 snapshot [PROJECT] | send FILE STATUS TITLE [LINK] [EXTRA_FILE]" >&2
        exit 2
        ;;
esac
