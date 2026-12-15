#!/usr/bin/env bash
# Automated encrypted PostgreSQL backup (3-2-1):
#   pg_dump -Fc --compress=zstd (on tmpfs RAM) -> pg_restore --list verify -> age encrypt (public key only)
#   -> atomic local write + count-based retention -> optional append-only S3 upload via rclone
#   -> atomic Prometheus textfile metrics + Discord alert on failure.
set -Eeuo pipefail
umask 077

PGHOST="${PGHOST:-postgres}"
PGPORT="${PGPORT:-5432}"
PGUSER="${PGUSER:-backup_reader}"
BACKUP_DATABASES="${BACKUP_DATABASES:-cryptoexchange}"
BACKUP_DIR="${BACKUP_DIR:-/backups}"
METRICS_DIR="${METRICS_DIR:-/metrics}"
LOCAL_DAILY_KEEP="${LOCAL_DAILY_KEEP:-3}"
LOCAL_WEEKLY_KEEP="${LOCAL_WEEKLY_KEEP:-1}"

log() {
    printf '%s [pg-backup] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"
}

notify_discord() {
    local message="$1"
    [ -n "${DISCORD_WEBHOOK_URL:-}" ] || return 0
    local escaped
    escaped=$(printf '%s' "$message" | awk 'BEGIN { ORS = "" } { gsub(/\\/, "\\\\"); gsub(/"/, "\\\""); if (NR > 1) print "\\n"; print }')
    curl -fsS --max-time 10 -H 'Content-Type: application/json' \
        -d "{\"content\": \"${escaped}\"}" \
        "$DISCORD_WEBHOOK_URL" >/dev/null 2>&1 || true
}

escape_pgpass() {
    printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/:/\\:/g'
}

prune_tier() {
    local dir="$1"
    local keep="$2"
    [ -d "$dir" ] || return 0
    local count=0
    local file
    # Sort newest-first by filename (UTC ISO timestamp prefix)
    while IFS= read -r file; do
        [ -n "$file" ] || continue
        count=$((count + 1))
        if [ "$count" -gt "$keep" ]; then
            rm -f -- "$file" "${file}.sha256"
            log "Pruned old archive: $file"
        fi
    done < <(find "$dir" -maxdepth 1 -type f -name '*.dump.age' | sort -r)
}

read_previous_last_success() {
    local db="$1"
    local prom_file="${METRICS_DIR}/pg_backup.prom"
    if [ -r "$prom_file" ]; then
        awk -v db="$db" '$1 == "pg_backup_last_success_timestamp_seconds{database=\"" db "\"}" { print $2; exit }' "$prom_file"
    fi
}

# Prevent overlapping runs
exec 9>/tmp/pg-backup.lock
if ! flock --nonblock 9; then
    log "Another backup is already running; skipping."
    exit 0
fi

work_dir=$(mktemp -d /tmp/pg-backup.XXXXXX)
cleanup() {
    rm -rf -- "$work_dir"
}
trap cleanup EXIT

# Fail-closed validation: never produce unencrypted backups
if [ -z "${AGE_PUBLIC_KEY:-}" ]; then
    log "ERROR: AGE_PUBLIC_KEY is not set; refusing to write unencrypted backups."
    notify_discord "❌ PostgreSQL backup failed: AGE_PUBLIC_KEY is not configured."
    exit 1
fi

if [ -z "${BACKUP_DB_PASSWORD:-}" ]; then
    log "ERROR: BACKUP_DB_PASSWORD is not set."
    notify_discord "❌ PostgreSQL backup failed: BACKUP_DB_PASSWORD is not configured."
    exit 1
fi

# Build 0600 PGPASSFILE on tmpfs so credentials never appear in process arguments
pgpass_file="${work_dir}/pgpass"
printf '%s:%s:*:%s:%s\n' \
    "$PGHOST" "$PGPORT" "$PGUSER" "$(escape_pgpass "$BACKUP_DB_PASSWORD")" > "$pgpass_file"
chmod 0600 "$pgpass_file"
export PGPASSFILE="$pgpass_file"

offsite_enabled=0
if [ -n "${OFFSITE_S3_BUCKET:-}" ] && [ -n "${OFFSITE_S3_ACCESS_KEY_ID:-}" ] && [ -n "${OFFSITE_S3_SECRET_ACCESS_KEY:-}" ]; then
    offsite_enabled=1
    export RCLONE_CONFIG_OFFSITE_TYPE="s3"
    export RCLONE_CONFIG_OFFSITE_PROVIDER="${OFFSITE_S3_PROVIDER:-Cloudflare}"
    export RCLONE_CONFIG_OFFSITE_ACCESS_KEY_ID="$OFFSITE_S3_ACCESS_KEY_ID"
    export RCLONE_CONFIG_OFFSITE_SECRET_ACCESS_KEY="$OFFSITE_S3_SECRET_ACCESS_KEY"
    export RCLONE_CONFIG_OFFSITE_REGION="${OFFSITE_S3_REGION:-auto}"
    export RCLONE_CONFIG_OFFSITE_NO_CHECK_BUCKET="true"
    if [ -n "${OFFSITE_S3_ENDPOINT:-}" ]; then
        export RCLONE_CONFIG_OFFSITE_ENDPOINT="$OFFSITE_S3_ENDPOINT"
    fi
else
    log "Off-site S3 upload disabled (OFFSITE_S3_BUCKET / credentials not set); running local encrypted backup only."
fi

metrics_tmp="${work_dir}/pg_backup.prom"
{
    echo "# HELP pg_backup_success Whether the last local encrypted PostgreSQL backup succeeded (1 = ok, 0 = failed)."
    echo "# TYPE pg_backup_success gauge"
    echo "# HELP pg_backup_last_success_timestamp_seconds Unix timestamp of the last successful local PostgreSQL backup."
    echo "# TYPE pg_backup_last_success_timestamp_seconds gauge"
    echo "# HELP pg_backup_size_bytes Size in bytes of the last encrypted PostgreSQL backup archive."
    echo "# TYPE pg_backup_size_bytes gauge"
    echo "# HELP pg_backup_duration_seconds Duration in seconds of the last PostgreSQL backup run."
    echo "# TYPE pg_backup_duration_seconds gauge"
    echo "# HELP pg_backup_offsite_enabled Whether off-site S3 backup upload is configured (1 = yes, 0 = no)."
    echo "# TYPE pg_backup_offsite_enabled gauge"
    echo "# HELP pg_backup_offsite_success Whether the last off-site S3 upload succeeded (1 = ok, 0 = failed)."
    echo "# TYPE pg_backup_offsite_success gauge"
} > "$metrics_tmp"

overall_failed=0
timestamp=$(date -u '+%Y-%m-%dT%H%M%SZ')
day_of_week=$(date -u '+%u')

for db in $BACKUP_DATABASES; do
    start_ts=$(date +%s)
    local_ok=0
    offsite_ok=0
    size_bytes=0
    prev_success=$(read_previous_last_success "$db" || true)
    last_success="${prev_success:-0}"

    base="${timestamp}_${db}"
    tmp_dump="${work_dir}/${base}.dump"
    tmp_enc="${work_dir}/${base}.dump.age"
    tmp_sha="${work_dir}/${base}.dump.age.sha256"

    log "Starting backup for database '${db}'..."

    if pg_dump \
            --host="$PGHOST" \
            --port="$PGPORT" \
            --username="$PGUSER" \
            --format=custom \
            --compress=zstd \
            --no-owner \
            --no-privileges \
            "$db" > "$tmp_dump" \
        && [ -s "$tmp_dump" ] \
        && pg_restore --list "$tmp_dump" >/dev/null \
        && age -r "$AGE_PUBLIC_KEY" -o "$tmp_enc" "$tmp_dump"; then

        # Remove plaintext dump from RAM immediately after encryption
        rm -f -- "$tmp_dump"

        (cd "$work_dir" && sha256sum "${base}.dump.age") > "$tmp_sha"
        size_bytes=$(wc -c < "$tmp_enc" | tr -d ' ')

        daily_dir="${BACKUP_DIR}/daily/${db}"
        weekly_dir="${BACKUP_DIR}/weekly/${db}"
        mkdir -p "$daily_dir" "$weekly_dir"

        # Atomic move into local daily archive
        cp "$tmp_enc" "${daily_dir}/.${base}.dump.age.tmp"
        mv "${daily_dir}/.${base}.dump.age.tmp" "${daily_dir}/${base}.dump.age"
        cp "$tmp_sha" "${daily_dir}/.${base}.dump.age.sha256.tmp"
        mv "${daily_dir}/.${base}.dump.age.sha256.tmp" "${daily_dir}/${base}.dump.age.sha256"

        # Weekly copy on Sundays (or when weekly directory has no baseline yet)
        existing_weekly=$(find "$weekly_dir" -maxdepth 1 -type f -name '*.dump.age' | wc -l | tr -d ' ')
        if [ "$day_of_week" = "7" ] || [ "$existing_weekly" -eq 0 ]; then
            cp "${daily_dir}/${base}.dump.age" "${weekly_dir}/.${base}.dump.age.tmp"
            mv "${weekly_dir}/.${base}.dump.age.tmp" "${weekly_dir}/${base}.dump.age"
            cp "${daily_dir}/${base}.dump.age.sha256" "${weekly_dir}/.${base}.dump.age.sha256.tmp"
            mv "${weekly_dir}/.${base}.dump.age.sha256.tmp" "${weekly_dir}/${base}.dump.age.sha256"
        fi

        prune_tier "$daily_dir" "$LOCAL_DAILY_KEEP"
        prune_tier "$weekly_dir" "$LOCAL_WEEKLY_KEEP"

        local_ok=1
        last_success=$(date +%s)
        log "Local encrypted backup succeeded for '${db}' (${size_bytes} bytes)."

        if [ "$offsite_enabled" -eq 1 ]; then
            offsite_prefix="${OFFSITE_S3_PREFIX:-postgres}"
            remote_base="offsite:${OFFSITE_S3_BUCKET}/${offsite_prefix}/${db}/${base}.dump.age"
            if rclone copyto --retries 3 --low-level-retries 5 --no-traverse --no-check-dest \
                    "${daily_dir}/${base}.dump.age" "$remote_base" \
                && rclone copyto --retries 3 --low-level-retries 5 --no-traverse --no-check-dest \
                    "${daily_dir}/${base}.dump.age.sha256" "${remote_base}.sha256"; then
                offsite_ok=1
                log "Off-site upload succeeded for '${db}' -> ${remote_base}"
            else
                offsite_ok=0
                overall_failed=1
                log "ERROR: Off-site upload failed for '${db}'."
                notify_discord "❌ PostgreSQL off-site backup upload failed for database \`${db}\` (local encrypted copy succeeded)."
            fi
        fi
    else
        rm -f -- "$tmp_dump" "$tmp_enc" "$tmp_sha"
        local_ok=0
        overall_failed=1
        log "ERROR: Local backup failed for '${db}'."
        notify_discord "❌ PostgreSQL backup failed for database \`${db}\`. Check \`postgres-backup\` container logs in Loki."
    fi

    end_ts=$(date +%s)
    duration=$((end_ts - start_ts))

    {
        printf 'pg_backup_success{database="%s"} %d\n' "$db" "$local_ok"
        printf 'pg_backup_last_success_timestamp_seconds{database="%s"} %s\n' "$db" "$last_success"
        printf 'pg_backup_size_bytes{database="%s"} %s\n' "$db" "$size_bytes"
        printf 'pg_backup_duration_seconds{database="%s"} %d\n' "$db" "$duration"
        printf 'pg_backup_offsite_enabled{database="%s"} %d\n' "$db" "$offsite_enabled"
        printf 'pg_backup_offsite_success{database="%s"} %d\n' "$db" "$offsite_ok"
    } >> "$metrics_tmp"
done

# Atomic write with 0644 so node-exporter (unprivileged) can scrape it
if [ -d "$METRICS_DIR" ] && [ -w "$METRICS_DIR" ]; then
    chmod 0644 "$metrics_tmp"
    cp "$metrics_tmp" "${METRICS_DIR}/.pg_backup.prom.tmp"
    chmod 0644 "${METRICS_DIR}/.pg_backup.prom.tmp"
    mv "${METRICS_DIR}/.pg_backup.prom.tmp" "${METRICS_DIR}/pg_backup.prom"
fi

exit "$overall_failed"
