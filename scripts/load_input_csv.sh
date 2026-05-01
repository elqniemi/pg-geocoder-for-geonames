#!/usr/bin/env bash
set -euo pipefail

if [ -f .env ]; then
  set -a
  . ./.env
  set +a
fi

DB_USER="${POSTGRES_USER:-geocoder}"
DB_NAME="${POSTGRES_DB:-geocoder}"
CSV_PATH="${1:-}"
. "$(dirname "$0")/lib/logging.sh"

if [ -z "$CSV_PATH" ]; then
  log_error "Usage: ./scripts/load_input_csv.sh data/input/places.csv"
  exit 2
fi

if [ ! -f "$CSV_PATH" ]; then
  log_error "Input CSV not found: $CSV_PATH"
  exit 2
fi

log_section "Load Generic Input"
log_metric "source file" "$CSV_PATH"
log_metric "file size" "$(du -h "$CSV_PATH" | awk '{print $1}')"

run_timed "Start PostgreSQL container" docker compose up -d db
run_timed "Ensure extensions" psql_exec -f /sql/00_extensions.sql
run_timed "Ensure schema" psql_exec -f /sql/01_schema.sql
run_timed "Ensure functions" psql_exec -f /sql/02_functions.sql
run_timed "Ensure indexes" psql_exec -f /sql/03_indexes.sql

run_timed "Clear previous input and review state" \
  psql_exec -c "TRUNCATE geocode_review_overrides, input_places, geocode_results;"

run_timed "Copy generic CSV into input_places" \
  psql_exec -c "\\copy input_places (id, city_name, country_code) FROM STDIN WITH (FORMAT csv, HEADER true)" < "$CSV_PATH"

run_timed "Analyze input_places" psql_exec -c "ANALYZE input_places;"

log_section "Input Stats"
print_sql_metrics "
  SELECT 'input rows', count(*)::text FROM input_places
  UNION ALL
  SELECT 'distinct countries', count(DISTINCT normalize_country_code(country_code))::text FROM input_places
  UNION ALL
  SELECT 'UK aliases mapped to GB', count(*)::text FROM input_places WHERE upper(country_code) = 'UK';
"

log_step "Top input countries"
psql_exec -c "
  SELECT normalize_country_code(country_code) AS country_code, count(*) AS rows
  FROM input_places
  GROUP BY 1
  ORDER BY count(*) DESC, country_code
  LIMIT 20;"

log_ok "Input ready for matching"
