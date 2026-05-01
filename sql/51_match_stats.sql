SELECT 'input rows' AS metric, count(*)::text AS value FROM input_places
UNION ALL
SELECT 'result rows', count(*)::text FROM geocode_results
UNION ALL
SELECT 'auto accept', count(*)::text FROM geocode_results WHERE best_match_type = 'auto_accept'
UNION ALL
SELECT 'review', count(*)::text FROM geocode_results WHERE best_match_type = 'review'
UNION ALL
SELECT 'reject', count(*)::text FROM geocode_results WHERE best_match_type = 'reject'
UNION ALL
SELECT 'no match', count(*)::text FROM geocode_results WHERE best_match_type = 'no_match'
UNION ALL
SELECT 'needs review', count(*)::text FROM geocode_results WHERE needs_review
UNION ALL
SELECT 'avg best score', coalesce(round(avg(best_score), 4)::text, 'n/a') FROM geocode_results;

