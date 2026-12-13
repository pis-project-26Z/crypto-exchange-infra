#!/bin/sh
# Creates the database and its owner for an environment if they are missing; an existing role is never changed.
#   DB_PASSWORD=... ensure-database.sh DATABASE USER
set -eu
database=$1
user=$2
container=${POSTGRES_CONTAINER:-postgres-postgres-1}

psql() { docker exec -i "$container" psql --username cryptoexchange --dbname postgres --tuples-only --no-align --quiet "$@"; }

if [ -z "$(psql --command "SELECT 1 FROM pg_roles WHERE rolname = '$user'")" ]; then
    # The password goes through stdin, so it is not visible in the process list
    printf "CREATE ROLE \"%s\" LOGIN PASSWORD '%s';\n" "$user" "$(printf %s "$DB_PASSWORD" | sed "s/'/''/g")" | psql
    echo "Created role $user"
fi
if [ -z "$(psql --command "SELECT 1 FROM pg_database WHERE datname = '$database'")" ]; then
    psql --command "CREATE DATABASE \"$database\" OWNER \"$user\""
    echo "Created database $database"
fi
# Only the owner may connect, so the environments cannot reach each other's database
psql --command "REVOKE CONNECT ON DATABASE \"$database\" FROM PUBLIC"
