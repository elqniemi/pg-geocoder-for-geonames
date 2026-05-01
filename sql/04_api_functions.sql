CREATE OR REPLACE FUNCTION geocode_distance_km(
    lat1 double precision,
    lon1 double precision,
    lat2 double precision,
    lon2 double precision
)
RETURNS double precision
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
AS $$
    SELECT 6371.0088 * 2 * asin(
        least(
            1.0,
            sqrt(
                power(sin(radians((lat2 - lat1) / 2)), 2)
                + cos(radians(lat1))
                * cos(radians(lat2))
                * power(sin(radians((lon2 - lon1) / 2)), 2)
            )
        )
    )
$$;

CREATE OR REPLACE FUNCTION geocode_lookup_place(
    query text,
    country_code text DEFAULT NULL,
    max_candidates integer DEFAULT 10,
    min_similarity double precision DEFAULT 0.50,
    auto_accept_score numeric DEFAULT 0.92,
    auto_accept_margin numeric DEFAULT 0.08,
    review_score numeric DEFAULT 0.80,
    allow_global_fuzzy boolean DEFAULT false
)
RETURNS TABLE (
    input_query text,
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
WITH request AS (
    SELECT
        query AS input_query,
        normalize_country_code(country_code) AS country_code,
        greatest(1, least(coalesce(max_candidates, 10), 100)) AS max_candidates,
        greatest(0.0, least(coalesce(min_similarity, 0.50), 1.0)) AS min_similarity,
        coalesce(allow_global_fuzzy, false) AS allow_global_fuzzy
),
input_variants AS (
    SELECT
        r.input_query,
        r.country_code,
        r.max_candidates,
        r.min_similarity,
        r.allow_global_fuzzy,
        v.variant_raw,
        v.variant_norm,
        v.variant_source,
        v.variant_weight
    FROM request r
    JOIN LATERAL input_place_name_variants(r.input_query) v ON true
),
exact_candidates AS (
    SELECT
        i.input_query,
        i.country_code AS requested_country_code,
        i.variant_raw,
        i.variant_norm,
        i.variant_source,
        i.variant_weight,
        c.geonameid,
        c.country_code,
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
        c.lon
    FROM input_variants i
    JOIN LATERAL (
        SELECT c.*
        FROM city_name_index c
        WHERE i.variant_norm IS NOT NULL
          AND c.name_norm = i.variant_norm
          AND (i.country_code IS NULL OR c.country_code = i.country_code)
        ORDER BY coalesce(c.population, 0) DESC, c.geonameid
        LIMIT greatest(i.max_candidates * 10, i.max_candidates)
    ) c ON true
),
has_exact_candidates AS (
    SELECT EXISTS (SELECT 1 FROM exact_candidates) AS has_exact
),
fuzzy_candidates AS (
    SELECT
        i.input_query,
        i.country_code AS requested_country_code,
        i.variant_raw,
        i.variant_norm,
        i.variant_source,
        i.variant_weight,
        c.geonameid,
        c.country_code,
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
        c.lon
    FROM input_variants i
    CROSS JOIN has_exact_candidates h
    JOIN LATERAL (
        SELECT c.*
        FROM city_name_index c
        WHERE NOT h.has_exact
          AND i.variant_norm IS NOT NULL
          AND length(i.variant_norm) >= 3
          AND (i.country_code IS NOT NULL OR i.allow_global_fuzzy)
          AND (i.country_code IS NULL OR c.country_code = i.country_code)
          AND c.name_norm <> i.variant_norm
          AND c.name_norm % i.variant_norm
          AND similarity(i.variant_norm, c.name_norm) >= i.min_similarity
        ORDER BY
            similarity(i.variant_norm, c.name_norm) DESC,
            coalesce(c.population, 0) DESC,
            c.geonameid
        LIMIT greatest(i.max_candidates * 5, i.max_candidates)
    ) c ON true
),
candidate_source AS (
    SELECT * FROM exact_candidates
    UNION ALL
    SELECT * FROM fuzzy_candidates
),
raw_candidates AS (
    SELECT
        s.*,
        similarity(s.variant_norm, s.name_norm)::numeric AS name_similarity,
        geocode_final_score(
            s.variant_norm,
            s.name_norm,
            s.variant_weight,
            s.name_source,
            s.is_preferred,
            s.is_short,
            s.is_colloquial,
            s.is_historic,
            s.feature_code,
            s.population
        ) AS final_score
    FROM candidate_source s
),
deduped AS (
    SELECT *
    FROM (
        SELECT
            rc.*,
            row_number() OVER (
                PARTITION BY rc.geonameid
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
            ORDER BY d.final_score DESC, d.name_similarity DESC, coalesce(d.population, 0) DESC, d.geonameid
        ) AS candidate_rank,
        count(*) OVER ()::integer AS total_candidates,
        lead(d.final_score) OVER (
            ORDER BY d.final_score DESC, d.name_similarity DESC, coalesce(d.population, 0) DESC, d.geonameid
        ) AS next_score
    FROM deduped d
),
top_candidates AS (
    SELECT ranked.*
    FROM ranked
    CROSS JOIN request r
    WHERE candidate_rank <= r.max_candidates
),
candidate_json AS (
    SELECT
        count(*)::integer AS candidate_count,
        jsonb_agg(
            jsonb_build_object(
                'geonameid', tc.geonameid,
                'name', tc.canonical_name,
                'country_code', tc.country_code,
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
),
best AS (
    SELECT *
    FROM ranked
    WHERE candidate_rank = 1
)
SELECT
    r.input_query,
    r.country_code,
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
FROM request r
LEFT JOIN best b ON true
LEFT JOIN candidate_json cj ON true
$$;

CREATE OR REPLACE FUNCTION reverse_geocode_place(
    latitude double precision,
    longitude double precision,
    country_code text DEFAULT NULL,
    max_candidates integer DEFAULT 10,
    radius_km double precision DEFAULT 50.0,
    feature_codes text[] DEFAULT NULL
)
RETURNS TABLE (
    geonameid bigint,
    name text,
    country_code text,
    admin1_code text,
    admin2_code text,
    lat double precision,
    lon double precision,
    feature_code text,
    population bigint,
    distance_km double precision
)
LANGUAGE sql
STABLE
AS $$
WITH request AS (
    SELECT
        latitude AS lat,
        longitude AS lon,
        normalize_country_code(country_code) AS country_code,
        greatest(1, least(coalesce(max_candidates, 10), 100)) AS max_candidates,
        greatest(0.1, coalesce(radius_km, 50.0)) AS radius_km,
        feature_codes
),
bounds AS (
    SELECT
        r.*,
        r.radius_km / 111.32 AS lat_delta,
        r.radius_km / greatest(111.32 * abs(cos(radians(r.lat))), 0.01) AS lon_delta
    FROM request r
),
candidates AS (
    SELECT
        g.geonameid,
        g.name,
        normalize_country_code(g.country_code) AS country_code,
        g.admin1_code,
        g.admin2_code,
        g.latitude AS lat,
        g.longitude AS lon,
        g.feature_code,
        g.population,
        geocode_distance_km(b.lat, b.lon, g.latitude, g.longitude) AS distance_km
    FROM bounds b
    JOIN geoname_raw g ON true
    WHERE g.feature_class = 'P'
      AND g.latitude BETWEEN b.lat - b.lat_delta AND b.lat + b.lat_delta
      AND g.longitude BETWEEN b.lon - b.lon_delta AND b.lon + b.lon_delta
      AND (b.country_code IS NULL OR normalize_country_code(g.country_code) = b.country_code)
      AND (b.feature_codes IS NULL OR g.feature_code = ANY(b.feature_codes))
)
SELECT
    c.geonameid,
    c.name,
    c.country_code,
    c.admin1_code,
    c.admin2_code,
    c.lat,
    c.lon,
    c.feature_code,
    c.population,
    round(c.distance_km::numeric, 4)::double precision AS distance_km
FROM candidates c, request r
WHERE c.distance_km <= r.radius_km
ORDER BY c.distance_km ASC, coalesce(c.population, 0) DESC, c.geonameid
LIMIT (SELECT max_candidates FROM request)
$$;
