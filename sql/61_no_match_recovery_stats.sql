SELECT 'No-match rows checked', count(*)::text
FROM geocode_no_match_recovery_results
UNION ALL
SELECT 'Recovery auto-accept', count(*)::text
FROM geocode_no_match_recovery_results
WHERE recovery_match_type = 'recovery_auto_accept'
UNION ALL
SELECT 'Recovery review', count(*)::text
FROM geocode_no_match_recovery_results
WHERE recovery_match_type = 'recovery_review'
UNION ALL
SELECT 'Still no match', count(*)::text
FROM geocode_no_match_recovery_results
WHERE recovery_match_type = 'still_no_match'
UNION ALL
SELECT 'Recovery reject', count(*)::text
FROM geocode_no_match_recovery_results
WHERE recovery_match_type = 'recovery_reject';
