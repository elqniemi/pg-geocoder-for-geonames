CREATE TABLE IF NOT EXISTS geoname_raw (
    geonameid bigint PRIMARY KEY,
    name text NOT NULL,
    asciiname text,
    alternatenames text,
    latitude double precision,
    longitude double precision,
    feature_class text,
    feature_code text,
    country_code text,
    cc2 text,
    admin1_code text,
    admin2_code text,
    admin3_code text,
    admin4_code text,
    population bigint,
    elevation integer,
    dem integer,
    timezone text,
    modification_date date
);

CREATE TABLE IF NOT EXISTS alternate_name_raw (
    alternate_name_id bigint PRIMARY KEY,
    geonameid bigint NOT NULL,
    isolanguage text,
    alternate_name text,
    is_preferred boolean,
    is_short boolean,
    is_colloquial boolean,
    is_historic boolean,
    from_date text,
    to_date text
);

-- Some GeoNames alternateNamesV2 rows have an empty alternate-name field.
-- Keep the raw dump loadable; city_name_index filters those rows out later.
ALTER TABLE alternate_name_raw
    ALTER COLUMN alternate_name DROP NOT NULL;

CREATE TABLE IF NOT EXISTS input_places (
    id bigint PRIMARY KEY,
    city_name text NOT NULL,
    country_code text NOT NULL
);

CREATE TABLE IF NOT EXISTS city_name_index (
    id bigserial PRIMARY KEY,
    geonameid bigint NOT NULL,
    country_code text NOT NULL,
    admin1_code text,
    admin2_code text,
    canonical_name text NOT NULL,
    name_raw text NOT NULL,
    name_norm text NOT NULL,
    language text,
    name_source text NOT NULL,
    is_preferred boolean NOT NULL DEFAULT false,
    is_short boolean NOT NULL DEFAULT false,
    is_colloquial boolean NOT NULL DEFAULT false,
    is_historic boolean NOT NULL DEFAULT false,
    feature_class text NOT NULL,
    feature_code text,
    population bigint,
    lat double precision,
    lon double precision,
    embedding vector(384),
    CONSTRAINT city_name_index_name_source_check
        CHECK (name_source IN ('canonical', 'ascii', 'alternate'))
);

-- A small number of GeoNames populated-place rows have a blank feature_code.
-- Scoring handles null feature codes, so keep the raw entity rather than
-- failing a long index build late.
ALTER TABLE city_name_index
    ALTER COLUMN feature_code DROP NOT NULL;

CREATE TABLE IF NOT EXISTS geocode_results (
    id bigint PRIMARY KEY,
    input_city text NOT NULL,
    country_code text NOT NULL,
    best_geonameid bigint,
    best_name text,
    matched_name text,
    best_lat double precision,
    best_lon double precision,
    best_feature_code text,
    best_population bigint,
    best_language text,
    best_match_type text NOT NULL,
    best_score numeric,
    second_best_score numeric,
    score_margin numeric,
    candidate_count integer NOT NULL,
    candidates_json jsonb NOT NULL,
    needs_review boolean NOT NULL,
    matched_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS geocode_review_overrides (
    input_id bigint PRIMARY KEY REFERENCES input_places(id) ON DELETE CASCADE,
    decision text NOT NULL,
    accepted_geonameid bigint,
    note text,
    reviewed_by text,
    reviewed_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT geocode_review_overrides_decision_check
        CHECK (decision IN ('accept', 'reject', 'no_match')),
    CONSTRAINT geocode_review_overrides_accept_requires_geonameid_check
        CHECK (
            (decision = 'accept' AND accepted_geonameid IS NOT NULL)
            OR (decision IN ('reject', 'no_match') AND accepted_geonameid IS NULL)
        )
);

CREATE OR REPLACE VIEW geocode_final AS
SELECT
    r.id,
    r.input_city,
    r.country_code,
    CASE
        WHEN o.decision = 'accept' THEN o.accepted_geonameid
        WHEN o.decision IN ('reject', 'no_match') THEN NULL
        ELSE r.best_geonameid
    END AS geonameid,
    CASE
        WHEN o.decision = 'accept' THEN g.name
        WHEN o.decision IN ('reject', 'no_match') THEN NULL
        ELSE r.best_name
    END AS name,
    CASE
        WHEN o.decision = 'accept' THEN g.latitude
        WHEN o.decision IN ('reject', 'no_match') THEN NULL
        ELSE r.best_lat
    END AS lat,
    CASE
        WHEN o.decision = 'accept' THEN g.longitude
        WHEN o.decision IN ('reject', 'no_match') THEN NULL
        ELSE r.best_lon
    END AS lon,
    CASE
        WHEN o.decision = 'accept' THEN g.feature_code
        WHEN o.decision IN ('reject', 'no_match') THEN NULL
        ELSE r.best_feature_code
    END AS feature_code,
    CASE
        WHEN o.decision = 'accept' THEN g.population
        WHEN o.decision IN ('reject', 'no_match') THEN NULL
        ELSE r.best_population
    END AS population,
    CASE
        WHEN o.decision = 'accept' THEN 'manual_accept'
        WHEN o.decision = 'reject' THEN 'manual_reject'
        WHEN o.decision = 'no_match' THEN 'manual_no_match'
        ELSE r.best_match_type
    END AS match_type,
    CASE
        WHEN o.decision = 'accept' THEN 1.00::numeric
        WHEN o.decision IN ('reject', 'no_match') THEN NULL
        ELSE r.best_score
    END AS score,
    r.score_margin,
    r.candidate_count,
    r.candidates_json,
    CASE
        WHEN o.decision IS NOT NULL THEN false
        ELSE r.needs_review
    END AS needs_review,
    o.decision AS override_decision,
    o.note AS override_note,
    o.reviewed_by,
    o.reviewed_at,
    r.matched_at
FROM geocode_results r
LEFT JOIN geocode_review_overrides o ON o.input_id = r.id
LEFT JOIN geoname_raw g ON g.geonameid = o.accepted_geonameid;
