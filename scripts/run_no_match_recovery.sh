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
RECOVERY_KEY_BATCH_SIZE="${RECOVERY_KEY_BATCH_SIZE:-1000}"
RECOVERY_APPEND="${RECOVERY_APPEND:-1}"
RECOVERY_GLOBAL_FALLBACK="${RECOVERY_GLOBAL_FALLBACK:-0}"
RECOVERY_MIN_SIMILARITY="${RECOVERY_MIN_SIMILARITY:-0.58}"
RECOVERY_MAX_CANDIDATES="${RECOVERY_MAX_CANDIDATES:-15}"

log_section "Run No-Match Recovery"
run_timed "Start PostgreSQL container" docker compose up -d db
run_timed "Ensure core matching functions" psql_exec -f /sql/02_functions.sql
run_timed "Ensure no-match recovery schema" psql_exec -f /sql/60_no_match_recovery.sql

log_section "No-Match Recovery Plan"
total_no_match="$(psql_quiet -c "SELECT count(*) FROM geocode_final WHERE match_type = 'no_match';" | tr -d '[:space:]')"
total_keys="$(psql_quiet -c "
  SELECT count(*)
  FROM (
    SELECT 1
    FROM geocode_final
    WHERE match_type = 'no_match'
    GROUP BY normalize_country_code(country_code), normalize_place_name(input_city)
  ) distinct_keys;" | tr -d '[:space:]')"
log_metric "No-match rows" "$total_no_match"
log_metric "Distinct no-match keys" "$total_keys"
log_metric "Global fallback" "$RECOVERY_GLOBAL_FALLBACK"
log_metric "Min similarity" "$RECOVERY_MIN_SIMILARITY"
log_metric "Max candidates/variant" "$RECOVERY_MAX_CANDIDATES"

if [ "$RECOVERY_APPEND" = "1" ]; then
  existing_results="$(psql_quiet -c "SELECT count(*) FROM geocode_no_match_recovery_results;" | tr -d '[:space:]')"
  log_warn "Append mode enabled; keeping $existing_results existing geocode_no_match_recovery_results rows"
else
  run_timed "Clear previous geocode_no_match_recovery_results" psql_exec -c "TRUNCATE geocode_no_match_recovery_results;"
fi

log_section "Recovery Country Batches"
recovery_start="$(date +%s)"
recovered_key_total=0
while IFS='|' read -r -u 3 country row_count key_count; do
  [ -n "${country:-}" ] || continue
  existing_country="$(psql_quiet -c "SELECT count(*) FROM geocode_no_match_recovery_results WHERE normalize_country_code(input_country_code) = '$country';" | tr -d '[:space:]')"

  if [ "$RECOVERY_APPEND" = "1" ] && [ "$existing_country" -ge "$row_count" ]; then
    recovered_key_total=$((recovered_key_total + key_count))
    log_ok "Skip $country; already has $existing_country / $row_count recovery rows" "$recovery_start"
    continue
  fi

  log_step "Recover $country ($row_count no-match rows; $key_count distinct keys; batches of $RECOVERY_KEY_BATCH_SIZE)"
  country_start="$(date +%s)"

  key_start=1
  while [ "$key_start" -le "$key_count" ]; do
    key_end=$((key_start + RECOVERY_KEY_BATCH_SIZE - 1))
    if [ "$key_end" -gt "$key_count" ]; then
      key_end="$key_count"
    fi

    if [ "$RECOVERY_APPEND" = "1" ]; then
      missing_rows="$(psql_quiet -c "
        WITH normalized AS (
          SELECT
            id,
            normalize_country_code(country_code) AS country_code,
            normalize_place_name(input_city) AS city_norm
          FROM geocode_final
          WHERE match_type = 'no_match'
            AND normalize_country_code(country_code) = '$country'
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
        LEFT JOIN geocode_no_match_recovery_results r ON r.id = ci.id
        WHERE r.id IS NULL;" | tr -d '[:space:]')"

      if [ "$missing_rows" -eq 0 ]; then
        recovered_key_total=$((recovered_key_total + key_end - key_start + 1))
        log_ok "Skip $country keys $key_start-$key_end / $key_count; already complete" "$country_start"
        key_start=$((key_end + 1))
        continue
      fi
    fi

    start="$(date +%s)"
    psql_exec -q \
      -v country="$country" \
      -v key_start="$key_start" \
      -v key_end="$key_end" \
      -v enable_global_fallback="$RECOVERY_GLOBAL_FALLBACK" \
      -v min_similarity="$RECOVERY_MIN_SIMILARITY" \
      -v max_candidates="$RECOVERY_MAX_CANDIDATES" \
      -f /sql/62_insert_no_match_recovery_for_country.sql \
      >/dev/null </dev/null

    recovered_country="$(psql_quiet -c "SELECT count(*) FROM geocode_no_match_recovery_results WHERE normalize_country_code(input_country_code) = '$country';" | tr -d '[:space:]')"
    recovered_total="$(psql_quiet -c "SELECT count(*) FROM geocode_no_match_recovery_results;" | tr -d '[:space:]')"
    batch_keys=$((key_end - key_start + 1))
    recovered_key_total=$((recovered_key_total + batch_keys))

    now="$(date +%s)"
    country_elapsed=$((now - country_start))
    country_eta=0
    if [ "$key_end" -gt 0 ]; then
      country_eta=$((country_elapsed * (key_count - key_end) / key_end))
    fi

    recovery_elapsed=$((now - recovery_start))
    recovery_eta=0
    if [ "$recovered_key_total" -gt 0 ]; then
      recovery_eta=$((recovery_elapsed * (total_keys - recovered_key_total) / recovered_key_total))
    fi

    log_ok "Recovered $country keys $key_start-$key_end / $key_count; country $recovered_country / $row_count rows; cumulative $recovered_total / $total_no_match rows; ETA country $(log_duration "$country_eta"), all $(log_duration "$recovery_eta")" "$start"

    key_start=$((key_end + 1))
  done

  log_ok "Recovered $country complete" "$country_start"
done 3< <(
  psql_quiet -c "
    WITH normalized AS (
      SELECT
        normalize_country_code(country_code) AS country_code,
        normalize_place_name(input_city) AS city_norm
      FROM geocode_final
      WHERE match_type = 'no_match'
    ),
    grouped AS (
      SELECT country_code, city_norm, count(*) AS row_count
      FROM normalized
      GROUP BY country_code, city_norm
    )
    SELECT country_code, sum(row_count), count(*)
    FROM grouped
    GROUP BY country_code
    ORDER BY sum(row_count) DESC, country_code;"
)

run_timed "Analyze geocode_no_match_recovery_results" psql_exec -c "ANALYZE geocode_no_match_recovery_results;"

log_section "Recovery Stats"
print_sql_metrics "$(cat sql/61_no_match_recovery_stats.sql)"

log_step "Top recovery sources"
psql_exec -c "
  SELECT recovery_match_type, country_source, variant_source, count(*) AS rows
  FROM geocode_no_match_recovery_results
  GROUP BY recovery_match_type, country_source, variant_source
  ORDER BY rows DESC, recovery_match_type, country_source, variant_source
  LIMIT 20;"

log_section "Export Recovery Outputs"
log_step "Export geocode_no_match_recovery.csv"
start="$(date +%s)"
psql_exec -c "\\copy (
  SELECT *
  FROM geocode_no_match_recovery_results
  ORDER BY recovery_match_type, id
) TO STDOUT WITH (FORMAT csv, HEADER true)" \
  > data/output/geocode_no_match_recovery.csv
log_ok "Export geocode_no_match_recovery.csv" "$start"

log_step "Export geocode_no_match_recovery_review.csv"
start="$(date +%s)"
psql_exec -c "\\copy (
  SELECT *
  FROM geocode_no_match_recovery_results
  WHERE needs_review
  ORDER BY recovery_match_type, recovery_score DESC NULLS LAST, id
) TO STDOUT WITH (FORMAT csv, HEADER true)" \
  > data/output/geocode_no_match_recovery_review.csv
log_ok "Export geocode_no_match_recovery_review.csv" "$start"

log_step "Export geocode_final_with_recovery.csv"
start="$(date +%s)"
psql_exec -c "\\copy (
  SELECT
      f.id,
      f.input_city,
      CASE
          WHEN r.recovery_match_type = 'recovery_auto_accept' THEN r.recovery_country_code
          ELSE f.country_code
      END AS country_code,
      CASE WHEN r.recovery_match_type = 'recovery_auto_accept' THEN r.geonameid ELSE f.geonameid END AS geonameid,
      CASE WHEN r.recovery_match_type = 'recovery_auto_accept' THEN r.name ELSE f.name END AS name,
      CASE WHEN r.recovery_match_type = 'recovery_auto_accept' THEN r.lat ELSE f.lat END AS lat,
      CASE WHEN r.recovery_match_type = 'recovery_auto_accept' THEN r.lon ELSE f.lon END AS lon,
      CASE WHEN r.recovery_match_type = 'recovery_auto_accept' THEN r.feature_code ELSE f.feature_code END AS feature_code,
      CASE WHEN r.recovery_match_type = 'recovery_auto_accept' THEN r.population ELSE f.population END AS population,
      CASE WHEN r.recovery_match_type = 'recovery_auto_accept' THEN r.recovery_match_type ELSE f.match_type END AS match_type,
      CASE WHEN r.recovery_match_type = 'recovery_auto_accept' THEN r.recovery_score ELSE f.score END AS score,
      CASE WHEN r.recovery_match_type = 'recovery_auto_accept' THEN r.score_margin ELSE f.score_margin END AS score_margin,
      CASE WHEN r.recovery_match_type = 'recovery_auto_accept' THEN r.candidate_count ELSE f.candidate_count END AS candidate_count,
      CASE WHEN r.recovery_match_type = 'recovery_auto_accept' THEN r.candidates_json ELSE f.candidates_json END AS candidates_json,
      CASE WHEN r.recovery_match_type = 'recovery_auto_accept' THEN false ELSE f.needs_review END AS needs_review,
      f.override_decision,
      f.override_note,
      f.reviewed_by,
      f.reviewed_at,
      f.matched_at
  FROM geocode_final f
  LEFT JOIN geocode_no_match_recovery_results r ON r.id = f.id
  ORDER BY f.id
) TO STDOUT WITH (FORMAT csv, HEADER true)" \
  > data/output/geocode_final_with_recovery.csv
log_ok "Export geocode_final_with_recovery.csv" "$start"

log_section "Output Files"
log_metric "geocode_no_match_recovery.csv" "$(du -h data/output/geocode_no_match_recovery.csv | awk '{print $1}')"
log_metric "geocode_no_match_recovery_review.csv" "$(du -h data/output/geocode_no_match_recovery_review.csv | awk '{print $1}')"
log_metric "geocode_final_with_recovery.csv" "$(du -h data/output/geocode_final_with_recovery.csv | awk '{print $1}')"
log_ok "No-match recovery complete"
