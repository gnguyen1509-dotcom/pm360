#!/usr/bin/env bash
# Chạy toàn bộ kiểm thử trên PostgreSQL thật: migration rollback + DL01–DL20 + kịch bản A–E
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/test-migrations.sh
./scripts/db-reset.sh >/dev/null
node --test --test-concurrency=1 --test-reporter=spec tests/*.test.mjs
