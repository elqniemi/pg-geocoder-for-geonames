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

mkdir -p data/output
MATCH_KEY_BATCH_SIZE="${MATCH_KEY_BATCH_SIZE:-1000}"
MATCH_APPEND="${MATCH_APPEND:-0}"
MATCH_MODE="${MATCH_MODE:-auto}"
if [ "$MATCH_APPEND" = "1" ]; then
  MATCH_MODE="append"
fi
case "$MATCH_MODE" in
  auto|fresh|append|resume) ;;
  *)
    log_error "Unsupported MATCH_MODE=$MATCH_MODE; use auto, fresh, append, or resume"
    exit 2
    ;;
esac

log_section "Run Matching"
run_timed "Start PostgreSQL container" docker compose up -d db
run_timed "Ensure matching functions" psql_exec -f /sql/02_functions.sql

log_section "Input Match Plan"
print_sql_metrics "$(cat sql/49_input_match_stats.sql)"

total_input="$(psql_quiet -c "SELECT count(*) FROM input_places;" | tr -d '[:space:]')"
total_keys="$(psql_quiet -c "
  SELECT count(*)
  FROM (
    SELECT 1
    FROM input_places
    GROUP BY normalize_country_code(country_code), normalize_place_name(city_name)
  ) distinct_keys;" | tr -d '[:space:]')"
existing_results="$(psql_quiet -c "SELECT count(*) FROM geocode_results;" | tr -d '[:space:]')"
if [ "$MATCH_MODE" = "auto" ]; then
  if [ "$existing_results" -gt 0 ]; then
    MATCH_MODE="resume"
  else
    MATCH_MODE="fresh"
  fi
fi
if [ "$MATCH_MODE" = "append" ] || [ "$MATCH_MODE" = "resume" ]; then
  log_warn "Resume mode enabled; keeping $existing_results existing geocode_results rows"
else
  run_timed "Clear previous geocode_results" psql_exec -c "TRUNCATE geocode_results;"
fi

log_section "Country Batches"
match_start="$(date +%s)"
matched_key_total=0
tail_countries=()
tail_row_total=0
tail_key_total=0

match_country_key_range() {
  local country="$1"
  local row_count="$2"
  local key_count="$3"
  local key_label="${4:-$country}"
  local country_start
  local key_start

  log_step "Match $key_label ($row_count input rows; $key_count distinct keys; batches of $MATCH_KEY_BATCH_SIZE)"
  country_start="$(date +%s)"

  key_start=1
  while [ "$key_start" -le "$key_count" ]; do
    local key_end
    key_end=$((key_start + MATCH_KEY_BATCH_SIZE - 1))
    if [ "$key_end" -gt "$key_count" ]; then
      key_end="$key_count"
    fi

    if [ "$MATCH_MODE" = "append" ] || [ "$MATCH_MODE" = "resume" ]; then
      local missing_rows
      missing_rows="$(psql_quiet -c "
        WITH filter AS (
          SELECT regexp_split_to_array('$country', '\\s*,\\s*') AS countries
        ),
        normalized AS (
          SELECT
            id,
            normalize_country_code(country_code) AS country_code,
            normalize_place_name(city_name) AS city_norm
          FROM input_places, filter
          WHERE normalize_country_code(country_code) = ANY(filter.countries)
        ),
        all_keys AS (
          SELECT
            row_number() OVER (ORDER BY country_code, city_norm) AS key_id,
            country_code,
            city_norm
          FROM normalized
          GROUP BY country_code, city_norm
        ),
        chunk_input AS (
          SELECT n.id
          FROM normalized n
          JOIN all_keys k
            ON k.country_code = n.country_code
           AND k.city_norm IS NOT DISTINCT FROM n.city_norm
          WHERE k.key_id BETWEEN $key_start AND $key_end
        )
        SELECT count(*)
        FROM chunk_input ci
        LEFT JOIN geocode_results r ON r.id = ci.id
        WHERE r.id IS NULL;" | tr -d '[:space:]')"

      if [ "$missing_rows" -eq 0 ]; then
        matched_key_total=$((matched_key_total + key_end - key_start + 1))
        log_ok "Skip $key_label keys $key_start-$key_end / $key_count; already complete" "$country_start"
        key_start=$((key_end + 1))
        continue
      fi
    fi

    local start
    start="$(date +%s)"
    psql_exec -q \
      -v country="$country" \
      -v key_start="$key_start" \
      -v key_end="$key_end" \
      -f /sql/50_insert_results_for_country.sql \
      >/dev/null </dev/null

    local matched_country
    local matched_total
    matched_country="$(psql_quiet -c "
      WITH filter AS (
        SELECT regexp_split_to_array('$country', '\\s*,\\s*') AS countries
      )
      SELECT count(*)
      FROM input_places i
      JOIN geocode_results r ON r.id = i.id
      CROSS JOIN filter
      WHERE normalize_country_code(i.country_code) = ANY(filter.countries);" | tr -d '[:space:]')"
    matched_total="$(psql_quiet -c "
      SELECT count(*)
      FROM input_places i
      JOIN geocode_results r ON r.id = i.id;" | tr -d '[:space:]')"
    local batch_keys
    batch_keys=$((key_end - key_start + 1))
    matched_key_total=$((matched_key_total + batch_keys))

    local now
    local country_elapsed
    local country_eta
    local match_elapsed
    local match_eta
    now="$(date +%s)"
    country_elapsed=$((now - country_start))
    country_eta=0
    if [ "$key_end" -gt 0 ]; then
      country_eta=$((country_elapsed * (key_count - key_end) / key_end))
    fi

    match_elapsed=$((now - match_start))
    match_eta=0
    if [ "$matched_key_total" -gt 0 ]; then
      match_eta=$((match_elapsed * (total_keys - matched_key_total) / matched_key_total))
    fi

    log_ok "Matched $key_label keys $key_start-$key_end / $key_count; group $matched_country / $row_count rows; cumulative $matched_total / $total_input rows; ETA group $(log_duration "$country_eta"), all $(log_duration "$match_eta")" "$start"

    key_start=$((key_end + 1))
  done

  log_ok "Matched $key_label complete" "$country_start"
}

while IFS='|' read -r -u 3 country row_count key_count existing_country; do
  [ -n "${country:-}" ] || continue

  if { [ "$MATCH_MODE" = "append" ] || [ "$MATCH_MODE" = "resume" ]; } && [ "$existing_country" -ge "$row_count" ]; then
    matched_key_total=$((matched_key_total + key_count))
    log_ok "Skip $country; already has $existing_country / $row_count rows" "$match_start"
    continue
  fi

  if [ "$key_count" -lt "$MATCH_KEY_BATCH_SIZE" ]; then
    tail_countries+=("$country")
    tail_row_total=$((tail_row_total + row_count))
    tail_key_total=$((tail_key_total + key_count))
    continue
  fi

  match_country_key_range "$country" "$row_count" "$key_count"
done 3< <(
  psql_quiet -c "
    WITH normalized AS (
      SELECT
        normalize_country_code(country_code) AS country_code,
        normalize_place_name(city_name) AS city_norm
      FROM input_places
    ),
    grouped AS (
      SELECT country_code, city_norm, count(*) AS row_count
      FROM normalized
      GROUP BY country_code, city_norm
    ),
    country_stats AS (
      SELECT country_code, sum(row_count) AS row_count, count(*) AS key_count
      FROM grouped
      GROUP BY country_code
    ),
    existing_stats AS (
      SELECT normalize_country_code(i.country_code) AS country_code, count(*) AS existing_count
      FROM input_places i
      JOIN geocode_results r ON r.id = i.id
      GROUP BY normalize_country_code(i.country_code)
    )
    SELECT
      cs.country_code,
      cs.row_count,
      cs.key_count,
      coalesce(es.existing_count, 0)
    FROM country_stats cs
    LEFT JOIN existing_stats es ON es.country_code = cs.country_code
    ORDER BY cs.row_count DESC, cs.country_code;"
)

if [ "${#tail_countries[@]}" -gt 0 ]; then
  tail_country_csv="$(IFS=,; printf "%s" "${tail_countries[*]}")"
  match_country_key_range "$tail_country_csv" "$tail_row_total" "$tail_key_total" "${#tail_countries[@]} small countries"
fi

run_timed "Analyze geocode_results" psql_exec -c "ANALYZE geocode_results;"

log_section "Export Results"
log_step "Export geocode_results.csv"
start="$(date +%s)"
psql_exec -c "\\copy (SELECT * FROM geocode_results ORDER BY id) TO STDOUT WITH (FORMAT csv, HEADER true)" \
  > data/output/geocode_results.csv
log_ok "Export geocode_results.csv" "$start"

log_step "Export geocode_final.csv"
start="$(date +%s)"
psql_exec -c "\\copy (SELECT * FROM geocode_final ORDER BY id) TO STDOUT WITH (FORMAT csv, HEADER true)" \
  > data/output/geocode_final.csv
log_ok "Export geocode_final.csv" "$start"

log_step "Export geocode_review.csv"
start="$(date +%s)"
psql_exec -c "\\copy (SELECT * FROM geocode_results WHERE needs_review ORDER BY best_match_type, id) TO STDOUT WITH (FORMAT csv, HEADER true)" \
  > data/output/geocode_review.csv
log_ok "Export geocode_review.csv" "$start"

log_section "Match Stats"
print_sql_metrics "$(cat sql/51_match_stats.sql)"

log_step "Top countries by input volume"
psql_exec -f /sql/52_match_country_stats.sql

log_section "Output Files"
log_metric "geocode_results.csv" "$(du -h data/output/geocode_results.csv | awk '{print $1}')"
log_metric "geocode_final.csv" "$(du -h data/output/geocode_final.csv | awk '{print $1}')"
log_metric "geocode_review.csv" "$(du -h data/output/geocode_review.csv | awk '{print $1}')"
log_ok "Matching complete"
