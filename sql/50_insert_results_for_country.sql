SELECT set_config('geocoder.country_filter', :'country', false);
SELECT set_config('geocoder.key_start', :'key_start', false);
SELECT set_config('geocoder.key_end', :'key_end', false);

INSERT INTO geocode_results (
    id,
    input_city,
    country_code,
    best_geonameid,
    best_name,
    matched_name,
    best_lat,
    best_lon,
    best_feature_code,
    best_population,
    best_language,
    best_match_type,
    best_score,
    second_best_score,
    score_margin,
    candidate_count,
    candidates_json,
    needs_review
)
SELECT
    id,
    input_city,
    country_code,
    best_geonameid,
    best_name,
    matched_name,
    best_lat,
    best_lon,
    best_feature_code,
    best_population,
    best_language,
    best_match_type,
    best_score,
    second_best_score,
    score_margin,
    candidate_count,
    candidates_json,
    needs_review
FROM geocode_places()
ON CONFLICT (id) DO NOTHING;

SELECT set_config('geocoder.country_filter', '', false);
SELECT set_config('geocoder.key_start', '', false);
SELECT set_config('geocoder.key_end', '', false);
