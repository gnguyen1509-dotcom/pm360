#!/usr/bin/env bash
# Tạo lại DB thử nghiệm cô lập và chạy toàn bộ migration theo thứ tự. KHÔNG chạy trên production.
set -euo pipefail
DB="${PM360_DB:-pm360_test}"
PSQL="psql -h ${PGHOST:-/tmp} -p ${PGPORT:-5432} -U ${PGUSER:-postgres} -v ON_ERROR_STOP=1 -q"
cd "$(dirname "$0")/.."
$PSQL -d postgres -c "DROP DATABASE IF EXISTS $DB WITH (FORCE)" -c "CREATE DATABASE $DB"
$PSQL -d "$DB" -f db/local/00_supabase_shim.sql
for f in supabase/migrations/*.sql; do echo "→ $f"; $PSQL -d "$DB" -f "$f"; done
if [ "${1:-}" = "--seed" ]; then $PSQL -d "$DB" -f db/seed/seed_demo.sql; fi
echo "OK: $DB"
