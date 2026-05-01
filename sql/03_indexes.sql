CREATE INDEX IF NOT EXISTS geoname_raw_country_feature_idx
    ON geoname_raw (country_code, feature_class, feature_code);

CREATE INDEX IF NOT EXISTS geoname_raw_name_norm_idx
    ON geoname_raw (country_code, normalize_place_name(name));

CREATE INDEX IF NOT EXISTS alternate_name_raw_geonameid_idx
    ON alternate_name_raw (geonameid);

CREATE INDEX IF NOT EXISTS alternate_name_raw_name_norm_trgm_idx
    ON alternate_name_raw USING gin (normalize_place_name(alternate_name) gin_trgm_ops);

CREATE INDEX IF NOT EXISTS input_places_country_city_norm_idx
    ON input_places (normalize_country_code(country_code), normalize_place_name(city_name));

CREATE INDEX IF NOT EXISTS city_name_index_country_name_norm_idx
    ON city_name_index (country_code, name_norm);

CREATE INDEX IF NOT EXISTS city_name_index_name_norm_idx
    ON city_name_index (name_norm);

CREATE INDEX IF NOT EXISTS city_name_index_country_name_norm_gin_idx
    ON city_name_index USING gin (country_code, name_norm gin_trgm_ops);

CREATE INDEX IF NOT EXISTS city_name_index_name_norm_gin_idx
    ON city_name_index USING gin (name_norm gin_trgm_ops);

CREATE INDEX IF NOT EXISTS city_name_index_geonameid_idx
    ON city_name_index (geonameid);

CREATE INDEX IF NOT EXISTS city_name_index_feature_population_idx
    ON city_name_index (country_code, feature_code, population DESC);

CREATE INDEX IF NOT EXISTS geoname_raw_populated_country_lat_lon_idx
    ON geoname_raw (normalize_country_code(country_code), latitude, longitude)
    WHERE feature_class = 'P';

CREATE INDEX IF NOT EXISTS geoname_raw_populated_lat_lon_idx
    ON geoname_raw (latitude, longitude)
    WHERE feature_class = 'P';

CREATE INDEX IF NOT EXISTS geocode_review_overrides_decision_idx
    ON geocode_review_overrides (decision);
