#!/usr/bin/env bash
# Kiểm tra migration: chạy sạch → rollback → chạy lại (DB cô lập pm360_migtest)
set -euo pipefail
cd "$(dirname "$0")/.."
export PM360_DB=pm360_migtest
PSQL="psql -h ${PGHOST:-/tmp} -U ${PGUSER:-postgres} -v ON_ERROR_STOP=1 -q -d $PM360_DB"
./scripts/db-reset.sh >/dev/null
n1=$($PSQL -tAc "select count(*) from pg_tables where schemaname='public'")
$PSQL -f db/rollback/down_all.sql >/dev/null 2>&1
n0=$($PSQL -tAc "select count(*) from pg_tables where schemaname='public'")
for f in supabase/migrations/*.sql; do $PSQL -f "$f" >/dev/null; done
n2=$($PSQL -tAc "select count(*) from pg_tables where schemaname='public'")
echo "bảng sau migrate=$n1, sau rollback=$n0, sau migrate lại=$n2"
[ "$n0" = "0" ] && [ "$n1" = "$n2" ] && echo "MIGRATION ROLLBACK TEST: PASS" || { echo "MIGRATION ROLLBACK TEST: FAIL"; exit 1; }
