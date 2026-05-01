# GeoNames PostgreSQL Geocoder and FastAPI Service

This is a local, deterministic GeoNames-backed geocoder for API usage and batch
reconciliation. It avoids public geocoding APIs and public Nominatim for
gazetteer workloads that need repeatable results, bulk throughput, and
explainable candidate scoring.

The default matcher is:

1. GeoNames `allCountries` populated places.
2. GeoNames `alternateNamesV2` multilingual aliases.
3. PostgreSQL normalization with `unaccent`.
4. Exact normalized matches by country.
5. Indexed `pg_trgm` fuzzy candidates by country.
6. Deterministic scoring with explainable candidate JSON.
7. Manual review output for ambiguous or weak matches.

`pgvector` is available in the Docker image, but it is intentionally optional. City names are short proper nouns, so lexical matching plus gazetteer aliases is usually more trustworthy than semantic embeddings.

## Quick Start

Copy the environment template if you want to change credentials or the host port:

```bash
cp .env.example .env
```

Start and initialize PostgreSQL:

```bash
make init
```

Download GeoNames:

```bash
make download
```

Load GeoNames and build the flattened city index:

```bash
make load-geonames
```

`make load-geonames` is resumable. If `geoname_raw` already contains rows, it keeps the loaded `allCountries.zip` data, reloads `alternateNamesV2.zip`, and rebuilds `city_name_index`. To force a full clean reload:

```bash
make force-load-geonames
```

Start the API:

```bash
make api
```

Swagger UI is available at:

```text
http://localhost:8000/docs
```

For local development without Dockerizing the API:

```bash
make api-dev
```

## API

The API uses the same PostgreSQL normalization, indexes, and scoring as the
batch matcher. It is a populated-place geocoder, not a street-address parcel
geocoder; address-like strings are cleaned and split into place-name variants.

Endpoints:

- `GET /health`: database and index health.
- `GET /v1/normalize`: normalize one place name and return generated variants.
- `POST /v1/normalize`: normalize one place name from JSON.
- `POST /v1/normalize/batch`: normalize place names in batch.
- `GET /v1/geocode`: single forward lookup from query parameters.
- `POST /v1/geocode`: single forward lookup with full scoring options.
- `POST /v1/geocode/batch`: batch forward lookup.
- `GET /v1/reverse`: nearest populated places for a point.
- `POST /v1/reverse`: reverse lookup with full options.
- `POST /v1/reverse/batch`: batch reverse lookup.

Single forward lookup:

```bash
curl 'http://localhost:8000/v1/geocode?query=Amsterdam&country_code=NL'
```

Batch forward lookup:

```bash
curl -X POST 'http://localhost:8000/v1/geocode/batch' \
  -H 'content-type: application/json' \
  -d '{
    "items": [
      {"id": 1, "query": "Amsterdam", "country_code": "NL"},
      {"id": 2, "query": "Munich", "country_code": "DE"}
    ],
    "options": {"max_candidates": 10, "min_similarity": 0.5}
  }'
```

Normalize a place name with the same logic used by geocoding:

```bash
curl 'http://localhost:8000/v1/normalize?query=Alton,%20Hampshire'
```

Reverse lookup:

```bash
curl 'http://localhost:8000/v1/reverse?lat=52.3676&lon=4.9041&country_code=NL&radius_km=25'
```

Useful API options:

- `max_candidates`: number of candidates returned, capped at 100.
- `min_similarity`: trigram threshold for fuzzy forward matches.
- `allow_global_fuzzy`: enables fuzzy matching without a country code. Keep this
  off for high-throughput paths unless you really need global fuzzy search.
- `auto_accept_score`, `auto_accept_margin`, `review_score`: decision thresholds.
- `radius_km`: reverse-geocode search radius.
- `feature_codes`: optional reverse filter such as `["PPL", "PPLC"]`.

## Batch Reconciliation

Prepare an input CSV with exactly these headers:

```csv
id,city_name,country_code
1,Amsterdam,NL
2,Munich,DE
3,Sao Paulo,BR
```

Load it:

```bash
make load-input CSV=data/input/places.csv
```

For the included CAE pre-geocoding file, use the dataset-specific loader:

```bash
make load-loc-cae-input
```

That expects `data/01_loc_cae_win_2023_2019_pregeocoding.csv` with these columns:

```csv
"","TOWN","ISO_COUNTRY_CODE","loc_ID","town_country"
```

It stages the original file in `loc_cae_pregeocoding_raw`, validates non-empty town/country values and unique `loc_ID`, then maps:

- `loc_ID` to `input_places.id`
- `TOWN` to `input_places.city_name`
- `ISO_COUNTRY_CODE` to `input_places.country_code`

The matcher also handles this file's practical quirks:

- `UK` is normalized to GeoNames `GB`.
- comma-separated values such as `Alton, Hampshire` produce safe input variants, with the first component weighted highest.
- address-like suffixes and postal-code-like fragments are lightly cleaned before matching.

Run matching and export results:

```bash
make match
```

Outputs:

- `data/output/geocode_results.csv`: all inputs with best match and candidate JSON.
- `data/output/geocode_final.csv`: final output with any manual review overrides applied.
- `data/output/geocode_review.csv`: only rows that need review.

Run the separate no-match recovery pass when you want to revisit only rows
that are still `no_match` in `geocode_final.csv`:

```bash
make no-match-recovery
```

This pass does not delete or rewrite the original geocoding exports. It writes:

- `data/output/geocode_no_match_recovery.csv`: recovery candidates for original no-match rows.
- `data/output/geocode_no_match_recovery_review.csv`: recovery rows that still need review.
- `data/output/geocode_final_with_recovery.csv`: a separate final export with only high-confidence recovery auto-accepts layered in.

Like the main matcher, recovery runs by country and distinct normalized input
keys, prints per-batch progress and ETA, and can be resumed. By default it runs
in append mode and skips chunks that already have recovery rows:

```bash
make no-match-recovery
```

To force a clean recovery rebuild:

```bash
RECOVERY_APPEND=0 make no-match-recovery
```

To change progress granularity:

```bash
RECOVERY_KEY_BATCH_SIZE=250 make no-match-recovery
```

To make recovery faster and stricter on noisy address-heavy batches:

```bash
RECOVERY_MIN_SIMILARITY=0.65 RECOVERY_MAX_CANDIDATES=10 make no-match-recovery
```

The recovery matcher is deliberately more aggressive than the main matcher:

- strips CEDEX/postal markers and leading/postal numbers before retrying;
- splits multi-location text on commas, slashes, semicolons, pipes, and dash separators;
- extracts city-like tails after postcodes;
- retries the input country, explicit country hints in the text, and known territory expansions;
- adds exact global fallback candidates as review-only evidence for wrong-country inputs such as `Lisbon, BE`.

## Database Model

Main tables:

- `geoname_raw`: loaded from GeoNames `allCountries.txt`.
- `alternate_name_raw`: loaded from GeoNames `alternateNamesV2.txt`.
- `input_places`: your input rows.
- `city_name_index`: flattened searchable names from canonical, ASCII, and alternate names.
- `geocode_results`: reproducible output of the matcher.
- `geocode_review_overrides`: manual accept/reject/no-match decisions from review.

The flattened index stores one searchable row per name variant with:

- `geonameid`
- `country_code`
- `name_raw`
- `name_norm`
- `language`
- `name_source`
- preferred, short, colloquial, and historic flags
- feature code
- population
- latitude and longitude

## Matching Logic

Normalization is handled by `normalize_place_name(text)`:

- `lower`
- `unaccent`
- remove bracketed qualifiers
- strip punctuation and separators
- collapse repeated whitespace

Candidate generation is country-blocked:

```sql
SELECT *
FROM geocode_places();
```

The score is:

```text
final_score =
  0.70 * name_score
+ 0.10 * source_score
+ 0.10 * feature_score
+ 0.10 * population_score
- penalties
```

Decision rules:

- `auto_accept`: `best_score >= 0.92` and margin to second best is at least `0.08`
- `review`: `best_score >= 0.80` but not safe enough to auto-accept
- `reject`: candidates exist but `best_score < 0.80`
- `no_match`: no candidate found

Every output row includes `candidates_json`, so review is explainable instead of being a black box.

## Progress Logging

The scripts print phase-level progress and running stats without per-row logging:

- elapsed time for downloads, imports, index builds, matching, and exports
- loaded row counts for GeoNames, alternate names, city index, and inputs
- duplicate input-place savings before matching
- country-by-country match batches with distinct-key chunk progress, cumulative row counts, and rough ETA
- top input countries
- match distribution by `auto_accept`, `review`, `reject`, and `no_match`
- output file sizes

Matching progress is chunked by distinct normalized `(country_code, city_name)` keys. The default chunk size is 1000 keys; override it with `MATCH_KEY_BATCH_SIZE=250 make match` if you want more frequent progress updates. Countries with fewer keys than the chunk size are grouped into shared tail batches, so the end of a run does not pay the match-function startup cost once per tiny country.

If `geocode_results` already has rows, plain `make match` automatically resumes and keeps those rows. To force a clean rebuild, run:

```bash
MATCH_MODE=fresh make match
```

Resume mode keeps existing result rows, skips countries that are already complete, skips complete key chunks, and ignores duplicate result IDs if a partial chunk is retried. This is useful after an interrupted run, for example when France has already finished and the remaining countries should be appended. You can still request it explicitly with `MATCH_MODE=resume make match` or the older `MATCH_MODE=append make match`.

`make match` geocodes each distinct normalized `(country_code, city_name)` key once, then writes the same resolved result back to duplicate input rows. This avoids repeating fuzzy lookup work for duplicate place names.

## Generic Structure

Core paths:

- `sql/00_extensions.sql` through `sql/04_api_functions.sql`: reusable database
  bootstrap owned by `make init` and `scripts/init_db.sh`.
- `sql/10_build_city_name_index.sql`: derived GeoNames search index build after
  raw GeoNames data is loaded.
- `scripts/load_input_csv.sh`: generic `id,city_name,country_code` staging.
- `scripts/load_loc_cae_input.sh`: compatibility loader for the included LOC CAE
  input format.
- `geocoder_api/`: FastAPI service.

The dataset-specific LOC CAE route remains available, but the generic CSV and
API paths are first-class.

## Useful SQL

Inspect likely review rows:

```sql
SELECT id, input_city, country_code, best_name, matched_name, best_score, score_margin, candidates_json
FROM geocode_results
WHERE needs_review
ORDER BY best_match_type, best_score DESC;
```

Accept a reviewed candidate manually:

```sql
INSERT INTO geocode_review_overrides (input_id, decision, accepted_geonameid, note)
VALUES (42, 'accept', 2759794, 'Reviewed candidate list')
ON CONFLICT (input_id) DO UPDATE
SET decision = excluded.decision,
    accepted_geonameid = excluded.accepted_geonameid,
    note = excluded.note,
    reviewed_at = now();
```

Mark a row as intentionally unmatched:

```sql
INSERT INTO geocode_review_overrides (input_id, decision, note)
VALUES (43, 'no_match', 'No populated-place match in GeoNames')
ON CONFLICT (input_id) DO UPDATE
SET decision = excluded.decision,
    accepted_geonameid = NULL,
    note = excluded.note,
    reviewed_at = now();
```

Run with stricter fuzzy candidate generation:

```sql
SELECT *
FROM geocode_places(max_candidates => 20, min_similarity => 0.60);
```

Run with more conservative auto-accept:

```sql
SELECT *
FROM geocode_places(auto_accept_score => 0.95, auto_accept_margin => 0.12);
```

## Optional pgvector Fallback

The file `sql/70_optional_pgvector_fallback.sql` creates a placeholder vector fallback. Use it only after lexical matching fails, and do not let vector similarity directly choose winners without deterministic rescoring.

Recommended order:

1. Exact normalized name plus country.
2. GeoNames alternate-name and trigram matching.
3. Vector fallback for unresolved rows only.
4. Deterministic scoring and review thresholds.

## Notes

- The default pipeline loads only populated places, `feature_class = 'P'`, into `city_name_index`.
- POIs should be modeled separately. They need different feature classes, context, and scoring.
- For huge inputs, keep country codes populated. They are the most important blocking key.
- For very short names such as `Xi`, `As`, or `La`, expect review. Short fuzzy matches are deliberately penalized.

## Performance Notes

- Forward API batch mode sends the whole request as JSONB to PostgreSQL and runs
  lookup logic with a lateral SQL call per item, avoiding per-item connection
  overhead.
- Reverse API batch mode also executes as one database query.
- Exact global forward matches are supported, but fuzzy global matching is
  opt-in via `allow_global_fuzzy` because country-blocked trigram lookup is much
  faster and more precise.
- `city_name_index` has both country-blocked and global normalized-name indexes.
- `geoname_raw` has populated-place latitude/longitude indexes for reverse
  geocoding bounding-box prefilters before haversine distance sorting.

## License and Attribution

Repository code, SQL, and scripts are licensed under MIT; see `LICENSE`.

GeoNames data is licensed by GeoNames under Creative Commons Attribution 4.0.
When you download and use GeoNames data through this project, retain attribution
to GeoNames. See `NOTICE` for the attribution text and license link.
