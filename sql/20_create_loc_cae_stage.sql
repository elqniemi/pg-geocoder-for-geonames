CREATE TABLE IF NOT EXISTS loc_cae_pregeocoding_raw (
    source_row_id bigint PRIMARY KEY,
    town text NOT NULL,
    iso_country_code text NOT NULL,
    loc_id bigint NOT NULL,
    town_country text
);

CREATE INDEX IF NOT EXISTS loc_cae_pregeocoding_raw_loc_id_idx
    ON loc_cae_pregeocoding_raw (loc_id);

CREATE INDEX IF NOT EXISTS loc_cae_pregeocoding_raw_country_idx
    ON loc_cae_pregeocoding_raw (normalize_country_code(iso_country_code));

