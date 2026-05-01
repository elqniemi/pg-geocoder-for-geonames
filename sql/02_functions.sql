CREATE OR REPLACE FUNCTION normalize_country_code(value text)
RETURNS text
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
AS $$
    SELECT CASE nullif(upper(trim(value)), '')
        WHEN 'UK' THEN 'GB'
        ELSE nullif(upper(trim(value)), '')
    END
$$;

CREATE OR REPLACE FUNCTION cleanup_place_component(value text)
RETURNS text
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
AS $$
    SELECT nullif(
        btrim(
            regexp_replace(
                regexp_replace(
                    regexp_replace(
                        coalesce(value, ''),
                        '(^|[^[:alnum:]])(OT|UL\.?|AL\.?|NR|NO|CO\.?|P\.?O\.?|BOX|POSTAL|CODE|CEDEX)([^[:alnum:]]|$)',
                        ' ',
                        'gi'
                    ),
                    '(^|[^[:alnum:]])[[:alpha:]]{1,2}[0-9][[:alnum:] ]{1,8}([^[:alnum:]]|$)',
                    ' ',
                    'gi'
                ),
                '\s+',
                ' ',
                'g'
            )
        ),
        ''
    )
$$;

CREATE OR REPLACE FUNCTION normalize_place_name(value text)
RETURNS text
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
AS $$
    SELECT nullif(
        btrim(
            regexp_replace(
                regexp_replace(
                    regexp_replace(
                        lower(unaccent(coalesce(cleanup_place_component(value), ''))),
                        '\s*[\(\[].*?[\)\]]\s*',
                        ' ',
                        'g'
                    ),
                    '[^[:alnum:]]+',
                    ' ',
                    'g'
                ),
                '\s+',
                ' ',
                'g'
            )
        ),
        ''
    )
$$;

CREATE OR REPLACE FUNCTION input_place_name_variants(value text)
RETURNS TABLE (
    variant_raw text,
    variant_norm text,
    variant_source text,
    variant_weight numeric
)
LANGUAGE sql
STABLE
PARALLEL SAFE
AS $$
WITH parts AS (
    SELECT
        ordinality,
        cleanup_place_component(part) AS part_raw,
        normalize_place_name(part) AS part_norm
    FROM regexp_split_to_table(coalesce(value, ''), '\s*,\s*') WITH ORDINALITY AS split(part, ordinality)
),
variants AS (
    SELECT
        cleanup_place_component(value) AS variant_raw,
        normalize_place_name(value) AS variant_norm,
        'full'::text AS variant_source,
        1.00::numeric AS variant_weight

    UNION ALL

    SELECT
        part_raw,
        part_norm,
        CASE WHEN ordinality = 1 THEN 'first_comma_part' ELSE 'comma_part' END,
        CASE WHEN ordinality = 1 THEN 0.99::numeric ELSE 0.90::numeric END
    FROM parts
    WHERE part_norm IS NOT NULL
      AND length(part_norm) >= 3
      AND part_norm !~ '[0-9]'
      AND part_norm !~* '^(road|street|avenue|lane|drive|business park|university|department|office|building|unit|floor)$'

    UNION ALL

    SELECT
        regexp_replace(cleanup_place_component(value), '\s+[-/].*$', '', 'g'),
        normalize_place_name(regexp_replace(cleanup_place_component(value), '\s+[-/].*$', '', 'g')),
        'prefix_before_separator',
        0.94::numeric
    WHERE cleanup_place_component(value) ~ '\s+[-/]\s+'
)
SELECT DISTINCT ON (variant_norm)
    variant_raw,
    variant_norm,
    variant_source,
    variant_weight
FROM variants
WHERE variant_norm IS NOT NULL
  AND length(variant_norm) >= 2
ORDER BY
    variant_norm,
    variant_weight DESC,
    length(variant_raw);
$$;

CREATE OR REPLACE FUNCTION geocode_source_score(
    source text,
    is_preferred boolean,
    is_short boolean,
    is_colloquial boolean,
    is_historic boolean
)
RETURNS numeric
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
AS $$
    SELECT CASE
        WHEN coalesce(is_historic, false) THEN 0.20
        WHEN coalesce(is_colloquial, false) THEN 0.40
        WHEN coalesce(is_short, false) THEN 0.70
        WHEN source = 'canonical' THEN 1.00
        WHEN source = 'ascii' THEN 0.95
        WHEN source = 'alternate' AND coalesce(is_preferred, false) THEN 0.95
        WHEN source = 'alternate' THEN 0.90
        ELSE 0.50
    END
$$;

CREATE OR REPLACE FUNCTION geocode_feature_score(feature_code text)
RETURNS numeric
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
AS $$
    SELECT CASE upper(coalesce(feature_code, ''))
        WHEN 'PPLC' THEN 1.00
        WHEN 'PPLA' THEN 0.93
        WHEN 'PPLA2' THEN 0.88
        WHEN 'PPLA3' THEN 0.84
        WHEN 'PPLA4' THEN 0.80
        WHEN 'PPL' THEN 0.78
        WHEN 'PPLS' THEN 0.72
        WHEN 'PPLG' THEN 0.68
        WHEN 'PPLL' THEN 0.62
        WHEN 'PPLF' THEN 0.58
        WHEN 'PPLQ' THEN 0.55
        WHEN 'PPLX' THEN 0.45
        WHEN 'STLMT' THEN 0.40
        ELSE 0.50
    END
$$;

CREATE OR REPLACE FUNCTION geocode_population_score(population bigint)
RETURNS numeric
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
AS $$
    SELECT greatest(
        0.05,
        least(1.00, ln(greatest(coalesce(population, 0), 0) + 1) / ln(10000000 + 1))
    )::numeric
$$;

CREATE OR REPLACE FUNCTION geocode_name_score(
    input_norm text,
    candidate_norm text,
    source text
)
RETURNS numeric
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
AS $$
    SELECT CASE
        WHEN input_norm IS NULL OR candidate_norm IS NULL THEN 0.00
        WHEN input_norm = candidate_norm AND source = 'ascii' THEN 0.95
        WHEN input_norm = candidate_norm THEN 1.00
        ELSE greatest(0.00, least(0.94, similarity(input_norm, candidate_norm)))::numeric
    END
$$;

CREATE OR REPLACE FUNCTION geocode_penalty(
    input_norm text,
    candidate_norm text,
    is_short boolean,
    is_colloquial boolean,
    is_historic boolean
)
RETURNS numeric
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
AS $$
    SELECT
        (CASE WHEN coalesce(is_historic, false) THEN 0.10 ELSE 0 END) +
        (CASE WHEN coalesce(is_colloquial, false) THEN 0.05 ELSE 0 END) +
        (CASE
            WHEN coalesce(is_short, false)
                 AND length(coalesce(input_norm, '')) <= 3
                 AND input_norm IS DISTINCT FROM candidate_norm
            THEN 0.20
            ELSE 0
        END) +
        (CASE
            WHEN length(coalesce(input_norm, '')) <= 2
                 AND input_norm IS DISTINCT FROM candidate_norm
            THEN 0.20
            ELSE 0
        END)
$$;

CREATE OR REPLACE FUNCTION geocode_final_score(
    input_norm text,
    candidate_norm text,
    variant_weight numeric,
    source text,
    is_preferred boolean,
    is_short boolean,
    is_colloquial boolean,
    is_historic boolean,
    feature_code text,
    population bigint
)
RETURNS numeric
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
AS $$
    SELECT round(greatest(0.00, least(1.00,
        0.70 * geocode_name_score(input_norm, candidate_norm, source) * coalesce(variant_weight, 1.00) +
        0.10 * geocode_source_score(source, is_preferred, is_short, is_colloquial, is_historic) +
        0.10 * geocode_feature_score(feature_code) +
        0.10 * geocode_population_score(population) -
        geocode_penalty(input_norm, candidate_norm, is_short, is_colloquial, is_historic)
    )), 4)
$$;

CREATE OR REPLACE FUNCTION geocode_places(
    max_candidates integer DEFAULT 20,
    min_similarity double precision DEFAULT 0.50,
    auto_accept_score numeric DEFAULT 0.92,
    auto_accept_margin numeric DEFAULT 0.08,
    review_score numeric DEFAULT 0.80
)
RETURNS TABLE (
    id bigint,
    input_city text,
    country_code text,
    best_geonameid bigint,
    best_name text,
    matched_name text,
    best_lat double precision,
    best_lon double precision,
    best_feature_code text,
    best_population bigint,
    best_language text,
    best_match_type text,
    best_score numeric,
    second_best_score numeric,
    score_margin numeric,
    candidate_count integer,
    candidates_json jsonb,
    needs_review boolean
)
LANGUAGE sql
STABLE
AS $$
WITH normalized_input AS (
    SELECT
        i.id,
        i.city_name,
        normalize_country_code(i.country_code) AS country_code,
        normalize_place_name(i.city_name) AS city_norm
    FROM input_places i
    WHERE nullif(current_setting('geocoder.country_filter', true), '') IS NULL
       OR normalize_country_code(i.country_code) = ANY(
           regexp_split_to_array(
               nullif(current_setting('geocoder.country_filter', true), ''),
               '\s*,\s*'
           )
       )
),
all_distinct_input AS (
    SELECT
        row_number() OVER (ORDER BY country_code, city_norm) AS key_id,
        country_code,
        city_norm,
        min(city_name) AS city_name
    FROM normalized_input
    GROUP BY country_code, city_norm
),
distinct_input AS (
    SELECT *
    FROM all_distinct_input
    WHERE (
            nullif(current_setting('geocoder.key_start', true), '') IS NULL
            OR key_id >= nullif(current_setting('geocoder.key_start', true), '')::bigint
          )
      AND (
            nullif(current_setting('geocoder.key_end', true), '') IS NULL
            OR key_id <= nullif(current_setting('geocoder.key_end', true), '')::bigint
          )
),
input_variants AS (
    SELECT
        i.key_id,
        i.city_name,
        i.country_code,
        v.variant_raw,
        v.variant_norm,
        v.variant_source,
        v.variant_weight
    FROM distinct_input i
    JOIN LATERAL input_place_name_variants(i.city_name) v ON true
),
raw_candidates AS (
    SELECT
        i.key_id,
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
        ) AS final_score
    FROM input_variants i
    JOIN LATERAL (
        SELECT c.*
        FROM city_name_index c
        WHERE c.country_code = i.country_code
          AND i.variant_norm IS NOT NULL
          AND (
              c.name_norm = i.variant_norm
              OR (
                  length(i.variant_norm) >= 3
                  AND c.name_norm % i.variant_norm
                  AND similarity(i.variant_norm, c.name_norm) >= min_similarity
              )
          )
        ORDER BY
            (c.name_norm = i.variant_norm) DESC,
            similarity(i.variant_norm, c.name_norm) DESC,
            coalesce(c.population, 0) DESC
        LIMIT greatest(max_candidates * 5, max_candidates)
    ) c ON true
),
deduped AS (
    SELECT *
    FROM (
        SELECT
            rc.*,
            row_number() OVER (
                PARTITION BY rc.key_id, rc.geonameid
                ORDER BY rc.final_score DESC, rc.name_similarity DESC, coalesce(rc.population, 0) DESC
            ) AS geoname_rank
        FROM raw_candidates rc
    ) ranked_names
    WHERE geoname_rank = 1
),
ranked AS (
    SELECT
        d.*,
        row_number() OVER (
            PARTITION BY d.key_id
            ORDER BY d.final_score DESC, d.name_similarity DESC, coalesce(d.population, 0) DESC, d.geonameid
        ) AS candidate_rank,
        count(*) OVER (PARTITION BY d.key_id)::integer AS total_candidates,
        lead(d.final_score) OVER (
            PARTITION BY d.key_id
            ORDER BY d.final_score DESC, d.name_similarity DESC, coalesce(d.population, 0) DESC, d.geonameid
        ) AS next_score
    FROM deduped d
),
top_candidates AS (
    SELECT *
    FROM ranked
    WHERE candidate_rank <= max_candidates
),
candidate_json AS (
    SELECT
        tc.key_id,
        max(tc.total_candidates)::integer AS candidate_count,
        jsonb_agg(
            jsonb_build_object(
                'geonameid', tc.geonameid,
                'name', tc.canonical_name,
                'country_code', ni.country_code,
                'lat', tc.lat,
                'lon', tc.lon,
                'feature_code', tc.feature_code,
                'population', tc.population,
                'matched_name', tc.name_raw,
                'input_variant', tc.variant_raw,
                'input_variant_source', tc.variant_source,
                'language', tc.language,
                'name_source', tc.name_source,
                'name_similarity', round(tc.name_similarity, 4),
                'final_score', tc.final_score
            )
            ORDER BY tc.candidate_rank
        ) AS candidates_json
    FROM top_candidates tc
    JOIN distinct_input ni ON ni.key_id = tc.key_id
    GROUP BY tc.key_id
),
best AS (
    SELECT *
    FROM ranked
    WHERE candidate_rank = 1
)
SELECT
    ni.id,
    ni.city_name AS input_city,
    ni.country_code,
    b.geonameid AS best_geonameid,
    b.canonical_name AS best_name,
    b.name_raw AS matched_name,
    b.lat AS best_lat,
    b.lon AS best_lon,
    b.feature_code AS best_feature_code,
    b.population AS best_population,
    b.language AS best_language,
    CASE
        WHEN b.geonameid IS NULL THEN 'no_match'
        WHEN b.final_score >= auto_accept_score
             AND coalesce(b.final_score - b.next_score, 1.00) >= auto_accept_margin
        THEN 'auto_accept'
        WHEN b.final_score >= review_score THEN 'review'
        ELSE 'reject'
    END AS best_match_type,
    b.final_score AS best_score,
    b.next_score AS second_best_score,
    CASE
        WHEN b.final_score IS NULL THEN NULL
        ELSE coalesce(b.final_score - b.next_score, 1.00)
    END AS score_margin,
    coalesce(cj.candidate_count, 0) AS candidate_count,
    coalesce(cj.candidates_json, '[]'::jsonb) AS candidates_json,
    CASE
        WHEN b.geonameid IS NULL THEN true
        WHEN b.final_score >= auto_accept_score
             AND coalesce(b.final_score - b.next_score, 1.00) >= auto_accept_margin
        THEN false
        ELSE true
    END AS needs_review
FROM normalized_input ni
JOIN distinct_input di
  ON di.country_code = ni.country_code
 AND di.city_norm IS NOT DISTINCT FROM ni.city_norm
LEFT JOIN best b ON b.key_id = di.key_id
LEFT JOIN candidate_json cj ON cj.key_id = di.key_id
ORDER BY ni.id
$$;
