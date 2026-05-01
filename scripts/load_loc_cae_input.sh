#!/usr/bin/env bash
set -euo pipefail

if [ -f .env ]; then
  set -a
  . ./.env
  set +a
fi

DB_USER="${POSTGRES_USER:-geocoder}"
DB_NAME="${POSTGRES_DB:-geocoder}"
CSV_PATH="${1:-data/01_loc_cae_win_2023_2019_pregeocoding.csv}"

. "$(dirname "$0")/lib/logging.sh"

if [ ! -f "$CSV_PATH" ]; then
  log_error "Input CSV not found: $CSV_PATH"
  exit 2
fi

log_section "Load LOC CAE Input"
log_metric "source file" "$CSV_PATH"
log_metric "file size" "$(du -h "$CSV_PATH" | awk '{print $1}')"

run_timed "Start PostgreSQL container" docker compose up -d db
run_timed "Ensure schema" psql_exec -f /sql/00_extensions.sql
run_timed "Ensure tables" psql_exec -f /sql/01_schema.sql
run_timed "Ensure functions" psql_exec -f /sql/02_functions.sql
run_timed "Ensure indexes" psql_exec -f /sql/03_indexes.sql
run_timed "Ensure LOC CAE staging table" psql_exec -f /sql/20_create_loc_cae_stage.sql

run_timed "Clear previous input and review state" \
  psql_exec -c "TRUNCATE geocode_review_overrides, input_places, geocode_results, loc_cae_pregeocoding_raw;"

run_timed "Copy LOC CAE CSV into staging table" \
  psql_exec -c "\\copy loc_cae_pregeocoding_raw (source_row_id, town, iso_country_code, loc_id, town_country) FROM STDIN WITH (FORMAT csv, HEADER true)" < "$CSV_PATH"

run_timed "Validate LOC CAE staging data" \
  psql_exec -c "
    DO \$\$
    BEGIN
      IF EXISTS (SELECT 1 FROM loc_cae_pregeocoding_raw WHERE town IS NULL OR btrim(town) = '') THEN
        RAISE EXCEPTION 'LOC CAE CSV contains empty TOWN values';
      END IF;
      IF EXISTS (SELECT 1 FROM loc_cae_pregeocoding_raw WHERE iso_country_code IS NULL OR btrim(iso_country_code) = '') THEN
        RAISE EXCEPTION 'LOC CAE CSV contains empty ISO_COUNTRY_CODE values';
      END IF;
      IF EXISTS (
        SELECT 1
        FROM loc_cae_pregeocoding_raw
        GROUP BY loc_id
        HAVING count(*) > 1
      ) THEN
        RAISE EXCEPTION 'LOC CAE CSV contains duplicate loc_ID values';
      END IF;
    END
    \$\$;"

run_timed "Map LOC CAE rows into input_places" \
  psql_exec -c "
    INSERT INTO input_places (id, city_name, country_code)
    SELECT loc_id, town, iso_country_code
    FROM loc_cae_pregeocoding_raw
    ORDER BY loc_id;
    ANALYZE input_places;
    ANALYZE loc_cae_pregeocoding_raw;"

log_section "Input Stats"
print_sql_metrics "
  SELECT 'staged rows', count(*)::text FROM loc_cae_pregeocoding_raw
  UNION ALL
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

log_ok "LOC CAE input ready for matching"

