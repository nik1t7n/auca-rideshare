#!/usr/bin/env bash
# Creates the rideshare database from scratch: schema, rules, roles, indexes, seed data.
# Usage: scripts/setup_db.sh            (run from anywhere; uses your local PostgreSQL superuser)
set -euo pipefail
cd "$(dirname "$0")/.."

DB_NAME="${DB_NAME:-rideshare}"

# The app role password lives only in .env (git-ignored). Generate it on first run.
if [[ ! -f .env ]]; then
  pw="$(openssl rand -hex 16)"
  sed "s/__APP_PASSWORD__/${pw}/" .env.example > .env
  echo "Created .env with a new random password for rideshare_app"
fi
set -a; source .env; set +a

psql -q postgres -c "DROP DATABASE IF EXISTS ${DB_NAME} WITH (FORCE)"
psql -q postgres -c "CREATE DATABASE ${DB_NAME}"
psql -q "${DB_NAME}" -c "ALTER DATABASE ${DB_NAME} SET timezone = 'Asia/Bishkek'" -c "ALTER DATABASE ${DB_NAME} SET search_path = rideshare, public"

run() { psql -q -X -v ON_ERROR_STOP=1 -v db_name="${DB_NAME}" -v app_password="${APP_DB_PASSWORD}" -d "${DB_NAME}" -f "$1"; }
run db/01_schema.sql
run db/02_logic.sql
run db/03_roles.sql
run db/04_indexes.sql
run db/seed/seed.sql

psql -X -d "${DB_NAME}" -c "SET search_path = rideshare;
SELECT (SELECT count(*) FROM users) AS users, (SELECT count(*) FROM drivers) AS drivers,
       (SELECT count(*) FROM locations) AS places, (SELECT count(*) FROM rides) AS rides,
       (SELECT count(*) FROM bookings) AS bookings, (SELECT count(*) FROM payments) AS payments,
       (SELECT count(*) FROM reviews) AS reviews;"
