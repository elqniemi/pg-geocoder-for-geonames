#!/usr/bin/env bash
set -euo pipefail

if [ -f .env ]; then
  set -a
  . ./.env
  set +a
fi

DB_USER="${POSTGRES_USER:-geocoder}"
DB_NAME="${POSTGRES_DB:-geocoder}"
. "$(dirname "$0")/lib/logging.sh"

log_section "Initialize Database"
run_timed "Start PostgreSQL container" docker compose up -d db
run_timed "Enable extensions" psql_exec -f /sql/00_extensions.sql
run_timed "Ensure schema" psql_exec -f /sql/01_schema.sql
run_timed "Ensure matching functions" psql_exec -f /sql/02_functions.sql
run_timed "Ensure indexes" psql_exec -f /sql/03_indexes.sql
run_timed "Ensure API functions" psql_exec -f /sql/04_api_functions.sql
log_ok "Database SQL ready"
