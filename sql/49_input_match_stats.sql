WITH normalized AS (
    SELECT
        id,
        normalize_country_code(country_code) AS country_code,
        normalize_place_name(city_name) AS city_norm
    FROM input_places
),
groups AS (
    SELECT country_code, city_norm, count(*) AS rows
    FROM normalized
    GROUP BY country_code, city_norm
)
SELECT 'input rows' AS metric, count(*)::text AS value FROM normalized
UNION ALL
SELECT 'distinct match keys', count(*)::text FROM groups
UNION ALL
SELECT 'duplicate rows saved', (sum(rows) - count(*))::text FROM groups
UNION ALL
SELECT 'largest duplicate group', max(rows)::text FROM groups
UNION ALL
SELECT 'countries to process', count(DISTINCT country_code)::text FROM normalized;

