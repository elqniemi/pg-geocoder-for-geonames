SELECT 'geoname rows' AS metric, count(*)::text AS value FROM geoname_raw
UNION ALL
SELECT 'populated places', count(*)::text FROM geoname_raw WHERE feature_class = 'P'
UNION ALL
SELECT 'alternate names', count(*)::text FROM alternate_name_raw
UNION ALL
SELECT 'city index rows', count(*)::text FROM city_name_index
UNION ALL
SELECT 'city index countries', count(DISTINCT country_code)::text FROM city_name_index;

