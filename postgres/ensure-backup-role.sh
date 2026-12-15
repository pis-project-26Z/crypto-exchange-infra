#!/bin/sh
# Creates or updates the dedicated read-only backup role (backup_reader) and grants read access to the given databases.
#   BACKUP_DB_PASSWORD=... ensure-backup-role.sh [DATABASE ...]
set -eu

if [ -z "${BACKUP_DB_PASSWORD:-}" ]; then
    echo "BACKUP_DB_PASSWORD is required" >&2
    exit 1
fi

role=${BACKUP_DB_USER:-backup_reader}
container=${POSTGRES_CONTAINER:-postgres-postgres-1}
if [ "$#" -eq 0 ]; then
    set -- cryptoexchange
fi

psql() { docker exec -i "$container" psql -v ON_ERROR_STOP=1 --username cryptoexchange --dbname postgres --tuples-only --no-align --quiet "$@"; }

escaped_pw=$(printf %s "$BACKUP_DB_PASSWORD" | sed "s/'/''/g")

if [ -z "$(psql --command "SELECT 1 FROM pg_roles WHERE rolname = '$role'")" ]; then
    # Password goes through stdin so it never appears in the process list
    printf "CREATE ROLE \"%s\" LOGIN PASSWORD '%s';\n" "$role" "$escaped_pw" | psql
    echo "Created read-only backup role $role"
else
    printf "ALTER ROLE \"%s\" WITH LOGIN PASSWORD '%s';\n" "$role" "$escaped_pw" | psql
fi

psql --command "GRANT pg_read_all_data TO \"$role\""

for database in "$@"; do
    psql --command "GRANT CONNECT ON DATABASE \"$database\" TO \"$role\""
done
