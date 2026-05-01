CREATE OR REPLACE FUNCTION no_match_recovery_country_options(
    input_country_code text,
    input_city text
)
RETURNS TABLE (
    country_code text,
    country_source text,
    country_weight numeric
)
LANGUAGE sql
STABLE
PARALLEL SAFE
AS $$
WITH normalized AS (
    SELECT
        normalize_country_code(input_country_code) AS base_country_code,
        normalize_place_name(input_city) AS city_norm
),
explicit_hints AS (
    SELECT
        h.country_code,
        h.country_source,
        h.country_weight
    FROM normalized n
    JOIN (
        VALUES
            ('AT', 'country_hint', 1.00::numeric, '(^| )(autriche|austria|osterreich|vienna|vienne|wien)( |$)'),
            ('AU', 'country_hint', 1.00::numeric, '(^| )(australie|australia|sydney|melbourne|brisbane)( |$)'),
            ('BE', 'country_hint', 1.00::numeric, '(^| )(belgique|belgium|bruxelles|brussels|brussel|anvers|antwerp)( |$)'),
            ('BR', 'country_hint', 1.00::numeric, '(^| )(bresil|brazil|brasil|sao paulo|rio de janeiro)( |$)'),
            ('CA', 'country_hint', 1.00::numeric, '(^| )(canada|montreal|toronto|vancouver|quebec)( |$)'),
            ('CH', 'country_hint', 1.00::numeric, '(^| )(suisse|switzerland|schweiz|geneve|geneva|lausanne|zurich)( |$)'),
            ('CN', 'country_hint', 1.00::numeric, '(^| )(chine|china|beijing|pekin|shanghai|shenzhen)( |$)'),
            ('DE', 'country_hint', 1.00::numeric, '(^| )(allemagne|germany|deutschland|berlin|munich|munchen|hamburg|frankfurt|gersthofen)( |$)'),
            ('DK', 'country_hint', 1.00::numeric, '(^| )(danemark|denmark|copenhague|copenhagen|kobenhavn)( |$)'),
            ('ES', 'country_hint', 1.00::numeric, '(^| )(espagne|spain|espana|madrid|barcelone|barcelona|valencia)( |$)'),
            ('FI', 'country_hint', 1.00::numeric, '(^| )(finlande|finland|suomi|helsinki)( |$)'),
            ('GB', 'country_hint', 1.00::numeric, '(^| )(royaume uni|united kingdom|angleterre|england|ecosse|scotland|wales|londres|london|glamorgan|armagh|leamington|barnet)( |$)'),
            ('GR', 'country_hint', 1.00::numeric, '(^| )(grece|greece|athenes|athens)( |$)'),
            ('IE', 'country_hint', 1.00::numeric, '(^| )(irlande|ireland|dublin)( |$)'),
            ('IN', 'country_hint', 1.00::numeric, '(^| )(inde|india|gujarat|mumbai|delhi|bangalore)( |$)'),
            ('IT', 'country_hint', 1.00::numeric, '(^| )(italie|italy|italia|rome|roma|milan|milano|florence|firenze)( |$)'),
            ('JP', 'country_hint', 1.00::numeric, '(^| )(japon|japan|tokyo|osaka|kyoto)( |$)'),
            ('LU', 'country_hint', 1.00::numeric, '(^| )(luxembourg)( |$)'),
            ('MA', 'country_hint', 1.00::numeric, '(^| )(maroc|morocco|casablanca|rabat)( |$)'),
            ('MX', 'country_hint', 1.00::numeric, '(^| )(mexique|mexico|ciudad de mexico|mexico city)( |$)'),
            ('NL', 'country_hint', 1.00::numeric, '(^| )(pays bas|netherlands|holland|amsterdam|rotterdam|eindhoven)( |$)'),
            ('NO', 'country_hint', 1.00::numeric, '(^| )(norvege|norway|oslo)( |$)'),
            ('PL', 'country_hint', 1.00::numeric, '(^| )(pologne|poland|polska|warsaw|varsovie|krakow)( |$)'),
            ('PT', 'country_hint', 1.00::numeric, '(^| )(portugal|lisbonne|lisbon|lisboa|porto)( |$)'),
            ('RO', 'country_hint', 1.00::numeric, '(^| )(roumanie|romania|bucharest|bucarest)( |$)'),
            ('SE', 'country_hint', 1.00::numeric, '(^| )(suede|sweden|stockholm|goteborg|gothenburg)( |$)'),
            ('SG', 'country_hint', 1.00::numeric, '(^| )(singapour|singapore)( |$)'),
            ('TZ', 'country_hint', 1.00::numeric, '(^| )(tanzania|dar es salaam)( |$)'),
            ('US', 'country_hint', 1.00::numeric, '(^| )(etats unis|united states|usa|new york|los angeles|chicago|houston|boston)( |$)'),
            ('ZA', 'country_hint', 1.00::numeric, '(^| )(afrique du sud|south africa|johannesburg|cape town|capetown)( |$)')
    ) AS h(country_code, country_source, country_weight, pattern)
      ON n.city_norm ~ h.pattern
),
base_country AS (
    SELECT
        base_country_code AS country_code,
        'input_country'::text AS country_source,
        1.00::numeric AS country_weight
    FROM normalized
    WHERE base_country_code IS NOT NULL
),
territory_expansion AS (
    SELECT
        t.country_code,
        'territory_expansion'::text AS country_source,
        0.97::numeric AS country_weight
    FROM normalized n
    CROSS JOIN (
        VALUES
            ('FR', 'GP'), ('FR', 'MQ'), ('FR', 'GF'), ('FR', 'RE'), ('FR', 'YT'),
            ('FR', 'NC'), ('FR', 'PF'), ('FR', 'PM'), ('FR', 'BL'), ('FR', 'MF'), ('FR', 'WF'),
            ('GB', 'GG'), ('GB', 'JE'), ('GB', 'IM'), ('GB', 'GI'),
            ('NL', 'AW'), ('NL', 'CW'), ('NL', 'SX'), ('NL', 'BQ'),
            ('DK', 'FO'), ('DK', 'GL'),
            ('US', 'PR'), ('US', 'GU'), ('US', 'VI'), ('US', 'AS'), ('US', 'MP'),
            ('AU', 'CX'), ('AU', 'CC'), ('AU', 'NF'),
            ('NZ', 'CK'), ('NZ', 'NU'), ('NZ', 'TK'),
            ('CN', 'HK'), ('CN', 'MO'),
            ('NO', 'SJ')
    ) AS t(parent_country_code, country_code)
    WHERE n.base_country_code = t.parent_country_code
),
global_fallback AS (
    SELECT
        '*'::text AS country_code,
        'global_fallback'::text AS country_source,
        0.82::numeric AS country_weight
    FROM normalized
    WHERE coalesce(nullif(current_setting('geocoder.enable_global_fallback', true), ''), '0') = '1'
),
all_options AS (
    SELECT * FROM explicit_hints
    UNION ALL
    SELECT * FROM base_country
    UNION ALL
    SELECT * FROM territory_expansion
    UNION ALL
    SELECT * FROM global_fallback
)
SELECT DISTINCT ON (country_code)
    country_code,
    country_source,
    country_weight
FROM all_options
ORDER BY
    country_code,
    country_weight DESC,
    CASE country_source
        WHEN 'country_hint' THEN 1
        WHEN 'input_country' THEN 2
        WHEN 'territory_expansion' THEN 3
        ELSE 4
    END;
$$;

CREATE OR REPLACE FUNCTION no_match_recovery_variants(value text)
RETURNS TABLE (
    variant_raw text,
    variant_norm text,
    variant_source text,
    variant_weight numeric
)
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
AS $$
WITH original AS (
    SELECT
        cleanup_place_component(value) AS raw,
        coalesce(value, '') AS source_text
),
cleaned AS (
    SELECT
        raw,
        source_text,
        regexp_replace(raw, '\m(c[ée]dex|cedex)\s*[0-9]*\M', ' ', 'gi') AS without_cedex,
        regexp_replace(raw, '\m(cs|bp|b\.?p\.?|bo[iî]te\s+postale|postal|postale)\s*[0-9]*\M', ' ', 'gi') AS without_postal_terms,
        regexp_replace(raw, '\m(kaupunki|city|municipality|kommune|kommun|gemeinde|comune|ville|stad)\M', ' ', 'gi') AS without_municipality_terms,
        regexp_replace(raw, '\m([[:alpha:]]{4,})n\s+(kaupunki|city|municipality)\M', '\1', 'gi') AS finnish_genitive_municipality,
        regexp_replace(raw, '\m[0-9]+[[:alnum:]-]*\M', ' ', 'g') AS without_numbers,
        regexp_replace(raw, '\s+', ' ', 'g') AS collapsed
    FROM original
    WHERE raw IS NOT NULL
),
postcode_tail AS (
    SELECT
        (regexp_match(
            source_text,
            '(?:^|[^0-9])(?:[0-9]{2}\s?[0-9]{3}|[0-9]{5})\s+([[:alpha:]][[:alpha:] .''-]{2,})'
        ))[1] AS raw
    FROM original
),
separator_parts AS (
    SELECT
        regexp_replace(part, '^\s*(n[°o]?|no|nr)?\s*[0-9]+[):.]?\s*', '', 'i') AS raw,
        ordinality
    FROM original
    CROSS JOIN LATERAL regexp_split_to_table(
        source_text,
        '\s*(?:[,;/|]|[–—]|\s-\s)\s*'
    ) WITH ORDINALITY AS split(part, ordinality)
),
label_tails AS (
    SELECT (regexp_match(source_text, ':\s*([^,;/|–—]+)$'))[1] AS raw
    FROM original
    WHERE source_text ~ ':'
),
all_variants AS (
    SELECT raw AS variant_raw, 'full_rechecked'::text AS variant_source, 1.00::numeric AS variant_weight
    FROM cleaned

    UNION ALL

    SELECT without_cedex, 'strip_cedex', 0.96::numeric
    FROM cleaned

    UNION ALL

    SELECT without_postal_terms, 'strip_postal_terms', 0.92::numeric
    FROM cleaned

    UNION ALL

    SELECT without_municipality_terms, 'strip_municipality_terms', 0.93::numeric
    FROM cleaned

    UNION ALL

    SELECT finnish_genitive_municipality, 'finnish_genitive_municipality', 0.95::numeric
    FROM cleaned

    UNION ALL

    SELECT without_numbers, 'strip_numbers', 0.86::numeric
    FROM cleaned

    UNION ALL

    SELECT regexp_replace(without_cedex, '\m[0-9]+[[:alnum:]-]*\M', ' ', 'g'), 'strip_cedex_and_numbers', 0.90::numeric
    FROM cleaned

    UNION ALL

    SELECT raw, 'postcode_tail', 0.97::numeric
    FROM postcode_tail
    WHERE raw IS NOT NULL

    UNION ALL

    SELECT raw,
           CASE WHEN ordinality = 1 THEN 'first_separator_part' ELSE 'separator_part' END,
           CASE WHEN ordinality = 1 THEN 0.92::numeric ELSE 0.88::numeric END
    FROM separator_parts

    UNION ALL

    SELECT raw, 'label_tail', 0.84::numeric
    FROM label_tails
    WHERE raw IS NOT NULL
),
normalized AS (
    SELECT
        nullif(btrim(regexp_replace(variant_raw, '\s+', ' ', 'g')), '') AS variant_raw,
        normalize_place_name(variant_raw) AS variant_norm,
        variant_source,
        variant_weight
    FROM all_variants
)
SELECT DISTINCT ON (variant_norm)
    variant_raw,
    variant_norm,
    variant_source,
    variant_weight
FROM normalized
WHERE variant_norm IS NOT NULL
  AND length(variant_norm) BETWEEN 3 AND 80
  AND variant_norm !~ '^[0-9 ]+$'
  AND variant_norm !~* '^(rue|avenue|boulevard|allee|allée|route|road|street|lane|drive|parc|park|zi|zac|zai|cs|bp|cedex|courriel|telephone|téléphone|voir annexe|ne dotyczy)$'
  AND variant_norm !~* '^(sas|sa|sarl|gmbh|limited|ltd|inc|bod|f)$'
ORDER BY
    variant_norm,
    variant_weight DESC,
    length(variant_raw);
$$;

CREATE TABLE IF NOT EXISTS geocode_no_match_recovery_results (
    id bigint PRIMARY KEY,
    input_city text NOT NULL,
    input_country_code text NOT NULL,
    recovery_country_code text,
    country_source text,
    variant_raw text,
    variant_norm text,
    variant_source text,
    geonameid bigint,
    name text,
    matched_name text,
    lat double precision,
    lon double precision,
    feature_code text,
    population bigint,
    language text,
    recovery_match_type text NOT NULL,
    recovery_score numeric,
    second_best_score numeric,
    score_margin numeric,
    candidate_count integer NOT NULL,
    candidates_json jsonb NOT NULL,
    needs_review boolean NOT NULL,
    recovered_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS geocode_no_match_recovery_results_input_country_idx
    ON geocode_no_match_recovery_results (normalize_country_code(input_country_code));

CREATE INDEX IF NOT EXISTS geocode_no_match_recovery_results_match_type_idx
    ON geocode_no_match_recovery_results (recovery_match_type);
