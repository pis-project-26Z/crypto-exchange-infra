#!/usr/bin/env bash
# Disaster recovery and restore-drill helper for encrypted PostgreSQL (.dump.age) backups.
# Decrypts in a stream so plaintext dumps are never written to disk.
#
# Examples:
#   # Safe restore drill into a temporary database (leaves prod untouched):
#   postgres/restore.sh --verify-only --file backup.dump.age --key backup-private.key
#
#   # Full overwrite restore into production database:
#   postgres/restore.sh --file backup.dump.age --key backup-private.key --database cryptoexchange --confirm-overwrite
set -Eeuo pipefail

usage() {
    cat >&2 <<'EOF'
Usage: restore.sh --file BACKUP.dump.age --key PRIVATE.key [options]

Options:
  --file PATH            Path to the encrypted .dump.age backup file (required)
  --key PATH             Path to the age private identity key (required)
  --database NAME        Target database name (default: cryptoexchange)
  --container NAME       PostgreSQL Docker container name (default: postgres-postgres-1)
  --pg-user NAME         PostgreSQL admin user (default: cryptoexchange)
  --verify-only          Restore into a temporary database, inspect tables, then drop it
  --confirm-overwrite    Required when restoring directly into an existing database
EOF
    exit 2
}

backup_file=""
key_file=""
database="cryptoexchange"
container="${POSTGRES_CONTAINER:-postgres-postgres-1}"
pg_user="${POSTGRES_ADMIN_USER:-cryptoexchange}"
verify_only=0
confirm_overwrite=0

while [ "$#" -gt 0 ]; do
    case "$1" in
        --file) backup_file="${2:-}"; shift 2 ;;
        --key) key_file="${2:-}"; shift 2 ;;
        --database) database="${2:-}"; shift 2 ;;
        --container) container="${2:-}"; shift 2 ;;
        --pg-user) pg_user="${2:-}"; shift 2 ;;
        --verify-only) verify_only=1; shift ;;
        --confirm-overwrite) confirm_overwrite=1; shift ;;
        -h|--help) usage ;;
        *) echo "Unknown option: $1" >&2; usage ;;
    esac
done

[ -n "$backup_file" ] && [ -n "$key_file" ] || usage
[ -r "$backup_file" ] || { echo "Backup file not readable: $backup_file" >&2; exit 1; }
[ -r "$key_file" ] || { echo "Key file not readable: $key_file" >&2; exit 1; }

if ! command -v age >/dev/null 2>&1; then
    echo "Error: 'age' CLI is required on the operator machine to decrypt backups." >&2
    exit 1
fi

# Verify SHA-256 checksum if sidecar .sha256 file is present
if [ -r "${backup_file}.sha256" ]; then
    echo "Verifying SHA-256 checksum..."
    (cd "$(dirname "$backup_file")" && sha256sum -c "$(basename "$backup_file").sha256")
fi

psql_admin() {
    docker exec -i "$container" psql --username "$pg_user" --dbname postgres --tuples-only --no-align --quiet "$@"
}

if [ "$verify_only" -eq 1 ]; then
    temp_db="restore_verify_$(date -u '+%Y%m%d%H%M%S')"
    cleanup_temp_db() {
        psql_admin --command "DROP DATABASE IF EXISTS \"${temp_db}\" WITH (FORCE)" >/dev/null 2>&1 || true
    }
    trap cleanup_temp_db EXIT

    echo "Creating temporary verification database '${temp_db}'..."
    psql_admin --command "CREATE DATABASE \"${temp_db}\""

    echo "Decrypting and restoring into '${temp_db}' (streamed, no plaintext on disk)..."
    age -d -i "$key_file" "$backup_file" \
        | docker exec -i "$container" pg_restore --username "$pg_user" --dbname "$temp_db" --no-owner --no-privileges --exit-on-error

    table_count=$(docker exec -i "$container" psql --username "$pg_user" --dbname "$temp_db" --tuples-only --no-align --quiet \
        --command "SELECT count(*) FROM information_schema.tables WHERE table_schema = 'public'")
    echo "Restore verification PASSED: ${table_count} public tables restored cleanly in '${temp_db}'."
    exit 0
fi

if [ "$confirm_overwrite" -ne 1 ]; then
    echo "Refusing to overwrite database '${database}' without --confirm-overwrite (or use --verify-only for a safe drill)." >&2
    exit 1
fi

echo "Decrypting and restoring into '${database}' (--clean --if-exists)..."
age -d -i "$key_file" "$backup_file" \
    | docker exec -i "$container" pg_restore --username "$pg_user" --dbname "$database" --clean --if-exists --no-owner --no-privileges --exit-on-error

echo "Restore into '${database}' completed successfully."
