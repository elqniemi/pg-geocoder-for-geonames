TRUNCATE city_name_index;

INSERT INTO city_name_index (
    geonameid,
    country_code,
    admin1_code,
    admin2_code,
    canonical_name,
    name_raw,
    name_norm,
    language,
    name_source,
    is_preferred,
    is_short,
    is_colloquial,
    is_historic,
    feature_class,
    feature_code,
    population,
    lat,
    lon
)
WITH populated_places AS (
    SELECT *
    FROM geoname_raw
    WHERE feature_class = 'P'
      AND country_code IS NOT NULL
      AND country_code <> ''
      AND name IS NOT NULL
),
candidate_names AS (
    SELECT
        g.geonameid,
        normalize_country_code(g.country_code) AS country_code,
        g.admin1_code,
        g.admin2_code,
        g.name AS canonical_name,
        g.name AS name_raw,
        normalize_place_name(g.name) AS name_norm,
        NULL::text AS language,
        'canonical'::text AS name_source,
        true AS is_preferred,
        false AS is_short,
        false AS is_colloquial,
        false AS is_historic,
        g.feature_class,
        g.feature_code,
        g.population,
        g.latitude AS lat,
        g.longitude AS lon,
        1 AS source_rank
    FROM populated_places g

    UNION ALL

    SELECT
        g.geonameid,
        normalize_country_code(g.country_code) AS country_code,
        g.admin1_code,
        g.admin2_code,
        g.name AS canonical_name,
        g.asciiname AS name_raw,
        normalize_place_name(g.asciiname) AS name_norm,
        NULL::text AS language,
        'ascii'::text AS name_source,
        true AS is_preferred,
        false AS is_short,
        false AS is_colloquial,
        false AS is_historic,
        g.feature_class,
        g.feature_code,
        g.population,
        g.latitude AS lat,
        g.longitude AS lon,
        2 AS source_rank
    FROM populated_places g
    WHERE g.asciiname IS NOT NULL
      AND normalize_place_name(g.asciiname) IS DISTINCT FROM normalize_place_name(g.name)

    UNION ALL

    SELECT
        g.geonameid,
        normalize_country_code(g.country_code) AS country_code,
        g.admin1_code,
        g.admin2_code,
        g.name AS canonical_name,
        a.alternate_name AS name_raw,
        normalize_place_name(a.alternate_name) AS name_norm,
        nullif(a.isolanguage, '') AS language,
        'alternate'::text AS name_source,
        coalesce(a.is_preferred, false) AS is_preferred,
        coalesce(a.is_short, false) AS is_short,
        coalesce(a.is_colloquial, false) AS is_colloquial,
        coalesce(a.is_historic, false) AS is_historic,
        g.feature_class,
        g.feature_code,
        g.population,
        g.latitude AS lat,
        g.longitude AS lon,
        CASE
            WHEN coalesce(a.is_preferred, false) THEN 3
            WHEN coalesce(a.is_short, false) THEN 5
            WHEN coalesce(a.is_colloquial, false) THEN 6
            WHEN coalesce(a.is_historic, false) THEN 7
            ELSE 4
        END AS source_rank
    FROM populated_places g
    JOIN alternate_name_raw a ON a.geonameid = g.geonameid
    WHERE a.alternate_name IS NOT NULL
      AND nullif(a.isolanguage, '') IS DISTINCT FROM 'post'
      AND normalize_place_name(a.alternate_name) !~ '^[0-9]+$'
)
SELECT
    geonameid,
    country_code,
    admin1_code,
    admin2_code,
    canonical_name,
    name_raw,
    name_norm,
    language,
    name_source,
    is_preferred,
    is_short,
    is_colloquial,
    is_historic,
    feature_class,
    feature_code,
    population,
    lat,
    lon
FROM (
    SELECT
        cn.*,
        row_number() OVER (
            PARTITION BY geonameid, country_code, name_norm, coalesce(language, ''), name_source
            ORDER BY source_rank, length(name_raw)
        ) AS duplicate_rank
    FROM candidate_names cn
    WHERE cn.name_norm IS NOT NULL
) deduped
WHERE duplicate_rank = 1;

ANALYZE city_name_index;
