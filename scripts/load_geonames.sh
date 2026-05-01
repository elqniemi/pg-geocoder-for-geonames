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

FORCE_RELOAD="${FORCE_RELOAD:-0}"
if [ "${1:-}" = "--force" ]; then
  FORCE_RELOAD=1
fi

if [ ! -f data/raw/allCountries.zip ]; then
  log_error "Missing data/raw/allCountries.zip. Run ./scripts/download_geonames.sh first."
  exit 2
fi

if [ ! -f data/raw/alternateNamesV2.zip ]; then
  log_error "Missing data/raw/alternateNamesV2.zip. Run ./scripts/download_geonames.sh first."
  exit 2
fi

log_section "Load GeoNames"
log_metric "allCountries.zip" "$(du -h data/raw/allCountries.zip | awk '{print $1}')"
log_metric "alternateNamesV2.zip" "$(du -h data/raw/alternateNamesV2.zip | awk '{print $1}')"

run_timed "Start PostgreSQL container" docker compose up -d db
run_timed "Enable extensions" psql_exec -f /sql/00_extensions.sql
run_timed "Ensure schema" psql_exec -f /sql/01_schema.sql
run_timed "Ensure functions" psql_exec -f /sql/02_functions.sql

geoname_rows="$(psql_quiet -c "SELECT to_regclass('public.geoname_raw') IS NOT NULL;" | tr -d '[:space:]')"
if [ "$geoname_rows" = "t" ]; then
  geoname_rows="$(psql_quiet -c "SELECT count(*) FROM geoname_raw;" | tr -d '[:space:]')"
else
  geoname_rows="0"
fi

alternate_rows="$(psql_quiet -c "SELECT to_regclass('public.alternate_name_raw') IS NOT NULL;" | tr -d '[:space:]')"
if [ "$alternate_rows" = "t" ]; then
  alternate_rows="$(psql_quiet -c "SELECT count(*) FROM alternate_name_raw;" | tr -d '[:space:]')"
else
  alternate_rows="0"
fi

if [ "$FORCE_RELOAD" = "1" ]; then
  log_warn "Force reload requested; all GeoNames tables will be cleared."
  run_timed "Clear all GeoNames tables" \
    psql_exec -c "TRUNCATE geocode_review_overrides, alternate_name_raw, geoname_raw, city_name_index, geocode_results;"
  geoname_rows="0"
  alternate_rows="0"
elif [ "$geoname_rows" -gt 0 ]; then
  log_step "geoname_raw already has $geoname_rows rows; keeping allCountries.zip load."
  if [ "$alternate_rows" -gt 0 ]; then
    log_step "alternate_name_raw already has $alternate_rows rows; keeping alternateNamesV2.zip load."
    run_timed "Clear only derived GeoNames tables" \
      psql_exec -c "TRUNCATE geocode_review_overrides, city_name_index, geocode_results;"
  else
    run_timed "Clear rebuildable GeoNames tables" \
      psql_exec -c "TRUNCATE geocode_review_overrides, alternate_name_raw, city_name_index, geocode_results;"
  fi
elif [ "$alternate_rows" -gt 0 ]; then
  log_step "alternate_name_raw already has $alternate_rows rows; keeping alternateNamesV2.zip load."
  run_timed "Clear tables that depend on allCountries.zip" \
    psql_exec -c "TRUNCATE geocode_review_overrides, geoname_raw, city_name_index, geocode_results;"
else
  run_timed "Clear GeoNames tables" \
    psql_exec -c "TRUNCATE geocode_review_overrides, alternate_name_raw, geoname_raw, city_name_index, geocode_results;"
fi

if [ "$geoname_rows" -gt 0 ]; then
  log_ok "Skipped allCountries.zip; geoname_raw is already populated"
else
  log_step "Loading allCountries.zip. This can take a few minutes."
  start="$(date +%s)"
  unzip -p data/raw/allCountries.zip allCountries.txt | psql_exec \
    -c "\\copy geoname_raw (geonameid, name, asciiname, alternatenames, latitude, longitude, feature_class, feature_code, country_code, cc2, admin1_code, admin2_code, admin3_code, admin4_code, population, elevation, dem, timezone, modification_date) FROM STDIN WITH (FORMAT text, DELIMITER E'\t', NULL '')"
  log_ok "Loaded allCountries.zip" "$start"
fi

if [ "$alternate_rows" -gt 0 ]; then
  log_ok "Skipped alternateNamesV2.zip; alternate_name_raw is already populated"
else
  log_step "Loading alternateNamesV2.zip."
  start="$(date +%s)"
  unzip -p data/raw/alternateNamesV2.zip alternateNamesV2.txt | psql_exec \
    -c "\\copy alternate_name_raw (alternate_name_id, geonameid, isolanguage, alternate_name, is_preferred, is_short, is_colloquial, is_historic, from_date, to_date) FROM STDIN WITH (FORMAT text, DELIMITER E'\t', NULL '')"
  log_ok "Loaded alternateNamesV2.zip" "$start"
fi

run_timed "Create indexes" psql_exec -f /sql/03_indexes.sql
run_timed "Build flattened city_name_index" psql_exec -f /sql/10_build_city_name_index.sql

log_section "GeoNames Stats"
print_sql_metrics "$(cat sql/11_geonames_stats.sql)"
log_ok "GeoNames index ready"
