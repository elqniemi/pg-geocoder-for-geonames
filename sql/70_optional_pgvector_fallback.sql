-- Optional rescue path, not part of the default city matcher.
--
-- Populate input_place_embeddings.embedding and city_name_index.embedding with
-- vectors from the same embedding model. Then create the HNSW index below and
-- use this only for rows where lexical matching produced no good candidate.

CREATE TABLE IF NOT EXISTS input_place_embeddings (
    input_place_id bigint PRIMARY KEY REFERENCES input_places(id) ON DELETE CASCADE,
    embedding vector(384) NOT NULL
);

CREATE INDEX IF NOT EXISTS city_name_index_embedding_hnsw_idx
    ON city_name_index
    USING hnsw (embedding vector_cosine_ops)
    WHERE embedding IS NOT NULL;

CREATE INDEX IF NOT EXISTS input_place_embeddings_embedding_hnsw_idx
    ON input_place_embeddings
    USING hnsw (embedding vector_cosine_ops);

CREATE OR REPLACE VIEW vector_fallback_candidates AS
SELECT
    i.id,
    c.geonameid,
    c.canonical_name,
    c.name_raw AS matched_name,
    c.language,
    c.feature_code,
    c.population,
    c.lat,
    c.lon,
    1 - (c.embedding <=> e.embedding) AS vector_score
FROM input_places i
JOIN input_place_embeddings e ON e.input_place_id = i.id
JOIN LATERAL (
    SELECT c.*
    FROM city_name_index c
    WHERE c.country_code = normalize_country_code(i.country_code)
      AND c.embedding IS NOT NULL
    ORDER BY c.embedding <=> e.embedding
    LIMIT 20
) c ON true
WHERE NOT EXISTS (
    SELECT 1
    FROM geocode_results r
    WHERE r.id = i.id
      AND r.best_score >= 0.80
);

