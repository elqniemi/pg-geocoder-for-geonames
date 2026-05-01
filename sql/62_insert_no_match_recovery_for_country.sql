SELECT set_config('geocoder.recovery_country_filter', :'country', false);
SELECT set_config('geocoder.recovery_key_start', :'key_start', false);
SELECT set_config('geocoder.recovery_key_end', :'key_end', false);
SELECT set_config('geocoder.enable_global_fallback', :'enable_global_fallback', false);
SELECT set_config('geocoder.recovery_min_similarity', :'min_similarity', false);
SELECT set_config('geocoder.recovery_max_candidates', :'max_candidates', false);

INSERT INTO geocode_no_match_recovery_results (
    id,
    input_city,
    input_country_code,
    recovery_country_code,
    country_source,
    variant_raw,
    variant_norm,
    variant_source,
    geonameid,
    name,
    matched_name,
    lat,
    lon,
    feature_code,
    population,
    language,
    recovery_match_type,
    recovery_score,
    second_best_score,
    score_margin,
    candidate_count,
    candidates_json,
    needs_review
)
WITH no_matches AS (
    SELECT
        f.id,
        f.input_city,
        f.country_code AS input_country_code,
        normalize_country_code(f.country_code) AS input_country_norm,
        normalize_place_name(f.input_city) AS input_city_norm
    FROM geocode_final f
    WHERE f.match_type = 'no_match'
      AND (
            nullif(current_setting('geocoder.recovery_country_filter', true), '') IS NULL
            OR normalize_country_code(f.country_code) = nullif(current_setting('geocoder.recovery_country_filter', true), '')
          )
),
all_distinct_input AS (
    SELECT
        row_number() OVER (ORDER BY input_country_norm, input_city_norm) AS key_id,
        input_country_norm,
        input_city_norm
    FROM no_matches
    GROUP BY input_country_norm, input_city_norm
),
distinct_input AS (
    SELECT *
    FROM all_distinct_input
    WHERE (
            nullif(current_setting('geocoder.recovery_key_start', true), '') IS NULL
            OR key_id >= nullif(current_setting('geocoder.recovery_key_start', true), '')::bigint
          )
      AND (
            nullif(current_setting('geocoder.recovery_key_end', true), '') IS NULL
            OR key_id <= nullif(current_setting('geocoder.recovery_key_end', true), '')::bigint
          )
),
chunk_input AS (
    SELECT n.*
    FROM no_matches n
    JOIN distinct_input di
      ON di.input_country_norm = n.input_country_norm
     AND di.input_city_norm IS NOT DISTINCT FROM n.input_city_norm
),
input_variants AS (
    SELECT
        n.id,
        n.input_city,
        n.input_country_code,
        co.country_code AS recovery_country_code,
        co.country_source,
        co.country_weight,
        v.variant_raw,
        v.variant_norm,
        v.variant_source,
        v.variant_weight
    FROM chunk_input n
    JOIN LATERAL no_match_recovery_country_options(n.input_country_code, n.input_city) co ON true
    JOIN LATERAL no_match_recovery_variants(n.input_city) v ON true
),
raw_candidates AS (
    SELECT
        i.id,
        i.input_city,
        i.input_country_code,
        c.country_code AS recovery_country_code,
        i.country_source,
        i.country_weight,
        i.variant_raw,
        i.variant_norm,
        i.variant_source,
        i.variant_weight,
        c.geonameid,
        c.canonical_name,
        c.name_raw,
        c.name_norm,
        c.language,
        c.name_source,
        c.is_preferred,
        c.is_short,
        c.is_colloquial,
        c.is_historic,
        c.feature_code,
        c.population,
        c.lat,
        c.lon,
        similarity(i.variant_norm, c.name_norm)::numeric AS name_similarity,
        round((
            geocode_final_score(
                i.variant_norm,
                c.name_norm,
                i.variant_weight,
                c.name_source,
                c.is_preferred,
                c.is_short,
                c.is_colloquial,
                c.is_historic,
                c.feature_code,
                c.population
            ) * i.country_weight
        ), 4) AS recovery_score
    FROM input_variants i
    JOIN LATERAL (
        SELECT c.*
        FROM city_name_index c
        WHERE (
              c.country_code = i.recovery_country_code
              OR i.recovery_country_code = '*'
          )
          AND (
              c.name_norm = i.variant_norm
              OR (
                  i.recovery_country_code <> '*'
                  AND i.country_source IN ('input_country', 'country_hint')
                  AND i.variant_weight >= 0.90
                  AND length(i.variant_norm) >= 4
                  AND c.name_norm % i.variant_norm
                  AND similarity(i.variant_norm, c.name_norm) >= coalesce(
                      nullif(current_setting('geocoder.recovery_min_similarity', true), '')::double precision,
                      0.58
                  )
              )
              OR (
                  i.recovery_country_code <> '*'
                  AND i.country_source = 'territory_expansion'
                  AND i.variant_weight >= 0.93
                  AND length(i.variant_norm) >= 5
                  AND c.name_norm % i.variant_norm
                  AND similarity(i.variant_norm, c.name_norm) >= greatest(
                      coalesce(
                          nullif(current_setting('geocoder.recovery_min_similarity', true), '')::double precision,
                          0.58
                      ),
                      0.68
                  )
              )
              OR (
                  i.recovery_country_code = '*'
                  AND length(i.variant_norm) >= 5
                  AND c.name_norm = i.variant_norm
              )
          )
        ORDER BY
            (c.name_norm = i.variant_norm) DESC,
            similarity(i.variant_norm, c.name_norm) DESC,
            coalesce(c.population, 0) DESC
        LIMIT coalesce(
            nullif(current_setting('geocoder.recovery_max_candidates', true), '')::integer,
            15
        )
    ) c ON true
),
deduped AS (
    SELECT *
    FROM (
        SELECT
            rc.*,
            row_number() OVER (
                PARTITION BY rc.id, rc.geonameid
                ORDER BY
                    rc.recovery_score DESC,
                    rc.name_similarity DESC,
                    coalesce(rc.population, 0) DESC,
                    rc.variant_weight DESC
            ) AS geoname_rank
        FROM raw_candidates rc
    ) ranked_names
    WHERE geoname_rank = 1
),
ranked AS (
    SELECT
        d.*,
        row_number() OVER (
            PARTITION BY d.id
            ORDER BY
                CASE
                    WHEN d.country_source = 'input_country' AND d.recovery_score >= 0.78 THEN 1
                    WHEN d.country_source = 'territory_expansion' AND d.recovery_score >= 0.88 THEN 2
                    WHEN d.country_source = 'country_hint' AND d.recovery_score >= 0.90 THEN 3
                    WHEN d.country_source = 'input_country' THEN 4
                    WHEN d.country_source = 'territory_expansion' THEN 5
                    WHEN d.country_source = 'country_hint' THEN 6
                    ELSE 7
                END,
                d.recovery_score DESC,
                d.name_similarity DESC,
                coalesce(d.population, 0) DESC,
                d.geonameid
        ) AS candidate_rank,
        count(*) OVER (PARTITION BY d.id)::integer AS total_candidates,
        lead(d.recovery_score) OVER (
            PARTITION BY d.id
            ORDER BY
                CASE
                    WHEN d.country_source = 'input_country' AND d.recovery_score >= 0.78 THEN 1
                    WHEN d.country_source = 'territory_expansion' AND d.recovery_score >= 0.88 THEN 2
                    WHEN d.country_source = 'country_hint' AND d.recovery_score >= 0.90 THEN 3
                    WHEN d.country_source = 'input_country' THEN 4
                    WHEN d.country_source = 'territory_expansion' THEN 5
                    WHEN d.country_source = 'country_hint' THEN 6
                    ELSE 7
                END,
                d.recovery_score DESC,
                d.name_similarity DESC,
                coalesce(d.population, 0) DESC,
                d.geonameid
        ) AS next_score
    FROM deduped d
),
top_candidates AS (
    SELECT *
    FROM ranked
    WHERE candidate_rank <= 20
),
candidate_json AS (
    SELECT
        tc.id,
        max(tc.total_candidates)::integer AS candidate_count,
        jsonb_agg(
            jsonb_build_object(
                'geonameid', tc.geonameid,
                'name', tc.canonical_name,
                'country_code', tc.recovery_country_code,
                'country_source', tc.country_source,
                'lat', tc.lat,
                'lon', tc.lon,
                'feature_code', tc.feature_code,
                'population', tc.population,
                'matched_name', tc.name_raw,
                'input_variant', tc.variant_raw,
                'input_variant_norm', tc.variant_norm,
                'input_variant_source', tc.variant_source,
                'language', tc.language,
                'name_source', tc.name_source,
                'name_similarity', round(tc.name_similarity, 4),
                'recovery_score', tc.recovery_score
            )
            ORDER BY tc.candidate_rank
        ) AS candidates_json
    FROM top_candidates tc
    GROUP BY tc.id
),
best AS (
    SELECT *
    FROM ranked
    WHERE candidate_rank = 1
)
SELECT
    n.id,
    n.input_city,
    n.input_country_code,
    b.recovery_country_code,
    b.country_source,
    b.variant_raw,
    b.variant_norm,
    b.variant_source,
    b.geonameid,
    b.canonical_name,
    b.name_raw,
    b.lat,
    b.lon,
    b.feature_code,
    b.population,
    b.language,
    CASE
        WHEN b.geonameid IS NULL THEN 'still_no_match'
        WHEN b.country_source = 'global_fallback' THEN 'recovery_review'
        WHEN b.recovery_score >= 0.90
             AND coalesce(b.recovery_score - b.next_score, 1.00) >= 0.06
             AND (b.name_norm = b.variant_norm OR b.name_similarity >= 0.86)
        THEN 'recovery_auto_accept'
        WHEN b.recovery_score >= 0.78 THEN 'recovery_review'
        ELSE 'recovery_reject'
    END AS recovery_match_type,
    b.recovery_score,
    b.next_score,
    CASE
        WHEN b.recovery_score IS NULL THEN NULL
        ELSE coalesce(b.recovery_score - b.next_score, 1.00)
    END AS score_margin,
    coalesce(cj.candidate_count, 0) AS candidate_count,
    coalesce(cj.candidates_json, '[]'::jsonb) AS candidates_json,
    CASE
        WHEN b.geonameid IS NULL THEN true
        WHEN b.country_source = 'global_fallback' THEN true
        WHEN b.recovery_score >= 0.90
             AND coalesce(b.recovery_score - b.next_score, 1.00) >= 0.06
             AND (b.name_norm = b.variant_norm OR b.name_similarity >= 0.86)
        THEN false
        ELSE true
    END AS needs_review
FROM chunk_input n
LEFT JOIN best b ON b.id = n.id
LEFT JOIN candidate_json cj ON cj.id = n.id
ORDER BY n.id
ON CONFLICT (id) DO NOTHING;

SELECT set_config('geocoder.recovery_country_filter', '', false);
SELECT set_config('geocoder.recovery_key_start', '', false);
SELECT set_config('geocoder.recovery_key_end', '', false);
SELECT set_config('geocoder.enable_global_fallback', '0', false);
SELECT set_config('geocoder.recovery_min_similarity', '', false);
SELECT set_config('geocoder.recovery_max_candidates', '', false);
