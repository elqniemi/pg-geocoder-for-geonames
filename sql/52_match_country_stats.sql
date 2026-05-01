SELECT
    country_code,
    count(*) AS input_rows,
    count(*) FILTER (WHERE best_match_type = 'auto_accept') AS auto_accept,
    count(*) FILTER (WHERE needs_review) AS needs_review,
    round(avg(best_score), 4) AS avg_best_score
FROM geocode_results
GROUP BY country_code
ORDER BY count(*) DESC, country_code
LIMIT 25;

