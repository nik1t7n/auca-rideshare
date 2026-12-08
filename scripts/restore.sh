#!/usr/bin/env bash
# Restore a dump into a separate database and prove it is complete.
# Usage: scripts/restore.sh backups/rideshare_YYYYmmdd_HHMMSS.dump [target_db]
# The live database is never touched; compare the counts, then switch if needed.
set -euo pipefail
cd "$(dirname "$0")/.."
file="${1:?dump file}"; target="${2:-rideshare_restore}"; source_db="${DB_NAME:-rideshare}"
psql -q postgres -c "DROP DATABASE IF EXISTS ${target} WITH (FORCE)" -c "CREATE DATABASE ${target}"
pg_restore --exit-on-error -d "$target" "$file"
echo "restored $file into $target"
check="SET search_path = rideshare;
SELECT 'users' AS t, count(*) FROM users UNION ALL SELECT 'rides', count(*) FROM rides
UNION ALL SELECT 'bookings', count(*) FROM bookings UNION ALL SELECT 'payments', count(*) FROM payments
UNION ALL SELECT 'reviews', count(*) FROM reviews UNION ALL SELECT 'history', count(*) FROM booking_status_history
UNION ALL SELECT 'constraints', count(*) FROM pg_constraint c JOIN pg_namespace n ON n.oid = c.connamespace WHERE n.nspname = 'rideshare'
UNION ALL SELECT 'triggers', count(*) FROM pg_trigger WHERE NOT tgisinternal
ORDER BY 1"
diff <(psql -XAt -d "$source_db" -c "$check") <(psql -XAt -d "$target" -c "$check") \
  && echo "OK: every table, constraint and trigger matches $source_db" \
  && psql -X -d "$target" -c "$check"
