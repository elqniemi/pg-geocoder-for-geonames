import asyncio
import json
from collections.abc import Sequence
from decimal import Decimal
from typing import Any

import asyncpg

from geocoder_api.config import Settings
from geocoder_api.models import (
    BatchGeocodeItem,
    BatchNormalizeItem,
    BatchReverseGeocodeItem,
    ForwardOptions,
    GeocodeResponse,
    NormalizeResponse,
    NormalizeVariant,
    ReverseCandidate,
    ReverseGeocodeResponse,
    ReverseOptions,
)


async def init_connection(connection: asyncpg.Connection, statement_timeout_ms: int) -> None:
    await connection.set_type_codec(
        "jsonb",
        encoder=json.dumps,
        decoder=json.loads,
        schema="pg_catalog",
    )
    await connection.set_type_codec(
        "json",
        encoder=json.dumps,
        decoder=json.loads,
        schema="pg_catalog",
    )
    await connection.execute(
        "SELECT set_config('statement_timeout', $1, false)",
        str(statement_timeout_ms),
    )
    await connection.execute("SET jit = off")


async def create_pool(settings: Settings) -> asyncpg.Pool:
    async def setup(connection: asyncpg.Connection) -> None:
        await init_connection(connection, settings.statement_timeout_ms)

    return await asyncpg.create_pool(
        dsn=settings.database_url,
        min_size=settings.pool_min_size,
        max_size=settings.pool_max_size,
        init=setup,
    )


def _to_float(value: Any) -> float | None:
    if value is None:
        return None
    if isinstance(value, Decimal):
        return float(value)
    return value


def _to_candidates(value: Any) -> list[dict[str, Any]]:
    if value is None:
        return []
    if isinstance(value, str):
        return json.loads(value)
    return value


def geocode_response_from_record(
    record: asyncpg.Record,
    item_id: str | int | None = None,
) -> GeocodeResponse:
    data = dict(record)
    return GeocodeResponse(
        id=item_id,
        input_query=data["input_query"],
        country_code=data["country_code"],
        best_geonameid=data["best_geonameid"],
        best_name=data["best_name"],
        matched_name=data["matched_name"],
        best_lat=data["best_lat"],
        best_lon=data["best_lon"],
        best_feature_code=data["best_feature_code"],
        best_population=data["best_population"],
        best_language=data["best_language"],
        best_match_type=data["best_match_type"],
        best_score=_to_float(data["best_score"]),
        second_best_score=_to_float(data["second_best_score"]),
        score_margin=_to_float(data["score_margin"]),
        candidate_count=data["candidate_count"],
        candidates=_to_candidates(data["candidates_json"]),
        needs_review=data["needs_review"],
    )


async def geocode_exact_one(
    pool: asyncpg.Pool,
    query: str,
    country_code: str | None,
    options: ForwardOptions,
    item_id: str | int | None = None,
) -> GeocodeResponse | None:
    async with pool.acquire() as connection:
        record = await connection.fetchrow(
            """
            WITH request AS (
                SELECT
                    $1::text AS input_query,
                    normalize_country_code($2::text) AS country_code,
                    greatest(1, least($3::integer, 100)) AS max_candidates
            ),
            input_variants AS (
                SELECT
                    r.input_query,
                    r.country_code,
                    r.max_candidates,
                    v.variant_raw,
                    v.variant_norm,
                    v.variant_source,
                    v.variant_weight
                FROM request r
                JOIN LATERAL input_place_name_variants(r.input_query) v ON true
            ),
            raw_candidates AS (
                SELECT
                    i.input_query,
                    i.country_code AS requested_country_code,
                    i.variant_raw,
                    i.variant_norm,
                    i.variant_source,
                    i.variant_weight,
                    c.geonameid,
                    c.country_code,
                    c.canonical_name,
                    c.name_raw,
                    c.name_norm,
                    c.language,
                    c.name_source,
                    c.is_preferred,
                    c.is_short,
                    c.is_colloquial,
                    c.is_historic,
                    c.feature_code,
                    c.population,
                    c.lat,
                    c.lon,
                    similarity(i.variant_norm, c.name_norm)::numeric AS name_similarity,
                    geocode_final_score(
                        i.variant_norm,
                        c.name_norm,
                        i.variant_weight,
                        c.name_source,
                        c.is_preferred,
                        c.is_short,
                        c.is_colloquial,
                        c.is_historic,
                        c.feature_code,
                        c.population
                    ) AS final_score
                FROM input_variants i
                JOIN city_name_index c
                  ON c.name_norm = i.variant_norm
                 AND (i.country_code IS NULL OR c.country_code = i.country_code)
            ),
            deduped AS (
                SELECT *
                FROM (
                    SELECT
                        rc.*,
                        row_number() OVER (
                            PARTITION BY rc.geonameid
                            ORDER BY
                                rc.final_score DESC,
                                rc.name_similarity DESC,
                                coalesce(rc.population, 0) DESC
                        ) AS geoname_rank
                    FROM raw_candidates rc
                ) ranked_names
                WHERE geoname_rank = 1
            ),
            ranked AS (
                SELECT
                    d.*,
                    row_number() OVER (
                        ORDER BY
                            d.final_score DESC,
                            d.name_similarity DESC,
                            coalesce(d.population, 0) DESC,
                            d.geonameid
                    ) AS candidate_rank,
                    lead(d.final_score) OVER (
                        ORDER BY
                            d.final_score DESC,
                            d.name_similarity DESC,
                            coalesce(d.population, 0) DESC,
                            d.geonameid
                    ) AS next_score
                FROM deduped d
            ),
            top_candidates AS (
                SELECT ranked.*
                FROM ranked
                CROSS JOIN request r
                WHERE candidate_rank <= r.max_candidates
            ),
            candidate_json AS (
                SELECT
                    count(*)::integer AS candidate_count,
                    jsonb_agg(
                        jsonb_build_object(
                            'geonameid', tc.geonameid,
                            'name', tc.canonical_name,
                            'country_code', tc.country_code,
                            'lat', tc.lat,
                            'lon', tc.lon,
                            'feature_code', tc.feature_code,
                            'population', tc.population,
                            'matched_name', tc.name_raw,
                            'input_variant', tc.variant_raw,
                            'input_variant_source', tc.variant_source,
                            'language', tc.language,
                            'name_source', tc.name_source,
                            'name_similarity', round(tc.name_similarity, 4),
                            'final_score', tc.final_score
                        )
                        ORDER BY tc.candidate_rank
                    ) AS candidates_json
                FROM top_candidates tc
            ),
            best AS (
                SELECT *
                FROM ranked
                WHERE candidate_rank = 1
            )
            SELECT
                r.input_query,
                r.country_code,
                b.geonameid AS best_geonameid,
                b.canonical_name AS best_name,
                b.name_raw AS matched_name,
                b.lat AS best_lat,
                b.lon AS best_lon,
                b.feature_code AS best_feature_code,
                b.population AS best_population,
                b.language AS best_language,
                CASE
                    WHEN b.geonameid IS NULL THEN 'no_match'
                    WHEN b.final_score >= $4::numeric
                         AND coalesce(
                             b.final_score - CASE WHEN r.max_candidates > 1 THEN b.next_score END,
                             1.00
                         ) >= $5::numeric
                    THEN 'auto_accept'
                    WHEN b.final_score >= $6::numeric THEN 'review'
                    ELSE 'reject'
                END AS best_match_type,
                b.final_score AS best_score,
                CASE WHEN r.max_candidates > 1 THEN b.next_score END AS second_best_score,
                CASE
                    WHEN b.final_score IS NULL THEN NULL
                    ELSE coalesce(
                        b.final_score - CASE WHEN r.max_candidates > 1 THEN b.next_score END,
                        1.00
                    )
                END AS score_margin,
                coalesce(cj.candidate_count, 0) AS candidate_count,
                coalesce(cj.candidates_json, '[]'::jsonb) AS candidates_json,
                CASE
                    WHEN b.geonameid IS NULL THEN true
                    WHEN b.final_score >= $4::numeric
                         AND coalesce(
                             b.final_score - CASE WHEN r.max_candidates > 1 THEN b.next_score END,
                             1.00
                         ) >= $5::numeric
                    THEN false
                    ELSE true
                END AS needs_review
            FROM request r
            LEFT JOIN best b ON true
            LEFT JOIN candidate_json cj ON true
            """,
            query,
            country_code,
            options.max_candidates,
            options.auto_accept_score,
            options.auto_accept_margin,
            options.review_score,
        )
    if record is None or record["candidate_count"] == 0:
        return None
    return geocode_response_from_record(record, item_id=item_id)


async def geocode_one(
    pool: asyncpg.Pool,
    query: str,
    country_code: str | None,
    options: ForwardOptions,
    item_id: str | int | None = None,
) -> GeocodeResponse:
    exact_response = await geocode_exact_one(pool, query, country_code, options, item_id=item_id)
    if exact_response is not None:
        return exact_response

    async with pool.acquire() as connection:
        record = await connection.fetchrow(
            """
            SELECT *
            FROM geocode_lookup_place(
                query => $1,
                country_code => $2,
                max_candidates => $3,
                min_similarity => $4,
                auto_accept_score => $5,
                auto_accept_margin => $6,
                review_score => $7,
                allow_global_fuzzy => $8
            )
            """,
            query,
            country_code,
            options.max_candidates,
            options.min_similarity,
            options.auto_accept_score,
            options.auto_accept_margin,
            options.review_score,
            options.allow_global_fuzzy,
        )
    if record is None:
        raise RuntimeError("geocode_lookup_place returned no row")
    return geocode_response_from_record(record, item_id=item_id)


def normalize_response_from_record(
    record: asyncpg.Record,
    item_id: str | int | None = None,
) -> NormalizeResponse:
    variants = [
        NormalizeVariant(
            variant_raw=item["variant_raw"],
            variant_norm=item["variant_norm"],
            variant_source=item["variant_source"],
            variant_weight=_to_float(item["variant_weight"]) or 0.0,
        )
        for item in _to_candidates(record["variants_json"])
    ]
    return NormalizeResponse(
        id=item_id,
        input_query=record["input_query"],
        normalized=record["normalized"],
        variants=variants,
    )


async def normalize_one(
    pool: asyncpg.Pool,
    query: str,
    item_id: str | int | None = None,
) -> NormalizeResponse:
    async with pool.acquire() as connection:
        record = await connection.fetchrow(
            """
            SELECT
                $1::text AS input_query,
                normalize_place_name($1::text) AS normalized,
                coalesce(
                    jsonb_agg(
                        jsonb_build_object(
                            'variant_raw', v.variant_raw,
                            'variant_norm', v.variant_norm,
                            'variant_source', v.variant_source,
                            'variant_weight', v.variant_weight
                        )
                        ORDER BY v.variant_weight DESC, length(v.variant_raw), v.variant_raw
                    ) FILTER (WHERE v.variant_norm IS NOT NULL),
                    '[]'::jsonb
                ) AS variants_json
            FROM input_place_name_variants($1::text) v
            """,
            query,
        )
    if record is None:
        raise RuntimeError("normalize query returned no row")
    return normalize_response_from_record(record, item_id=item_id)


async def normalize_many(
    pool: asyncpg.Pool,
    items: Sequence[BatchNormalizeItem],
) -> list[NormalizeResponse]:
    async with pool.acquire() as connection:
        records = await connection.fetch(
            """
            WITH payload AS (
                SELECT *
                FROM jsonb_to_recordset($1::jsonb)
                    AS item(ordinality int, id text, query text)
            )
            SELECT
                p.ordinality,
                p.id,
                p.query AS input_query,
                normalize_place_name(p.query) AS normalized,
                coalesce(
                    jsonb_agg(
                        jsonb_build_object(
                            'variant_raw', v.variant_raw,
                            'variant_norm', v.variant_norm,
                            'variant_source', v.variant_source,
                            'variant_weight', v.variant_weight
                        )
                        ORDER BY v.variant_weight DESC, length(v.variant_raw), v.variant_raw
                    ) FILTER (WHERE v.variant_norm IS NOT NULL),
                    '[]'::jsonb
                ) AS variants_json
            FROM payload p
            LEFT JOIN LATERAL input_place_name_variants(p.query) v ON true
            GROUP BY p.ordinality, p.id, p.query
            ORDER BY p.ordinality
            """,
            [
                {
                    "ordinality": index,
                    "id": None if item.id is None else str(item.id),
                    "query": item.query,
                }
                for index, item in enumerate(items)
            ],
        )
    return [normalize_response_from_record(record, item_id=record["id"]) for record in records]


async def geocode_many(
    pool: asyncpg.Pool,
    items: Sequence[BatchGeocodeItem],
    options: ForwardOptions,
) -> list[GeocodeResponse]:
    semaphore = asyncio.Semaphore(20)

    async def run_item(item: BatchGeocodeItem) -> GeocodeResponse:
        async with semaphore:
            return await geocode_one(
                pool,
                item.query,
                item.country_code,
                options,
                item_id=None if item.id is None else str(item.id),
            )

    return await asyncio.gather(*(run_item(item) for item in items))


def reverse_response_from_records(
    records: Sequence[asyncpg.Record],
    lat: float,
    lon: float,
    country_code: str | None,
    item_id: str | int | None = None,
) -> ReverseGeocodeResponse:
    candidates = [ReverseCandidate(**dict(record)) for record in records]
    return ReverseGeocodeResponse(
        id=item_id,
        input_lat=lat,
        input_lon=lon,
        country_code=country_code,
        best=candidates[0] if candidates else None,
        candidates=candidates,
    )


async def reverse_one(
    pool: asyncpg.Pool,
    lat: float,
    lon: float,
    country_code: str | None,
    options: ReverseOptions,
    item_id: str | int | None = None,
) -> ReverseGeocodeResponse:
    async with pool.acquire() as connection:
        records = await connection.fetch(
            """
            SELECT *
            FROM reverse_geocode_place(
                latitude => $1,
                longitude => $2,
                country_code => $3,
                max_candidates => $4,
                radius_km => $5,
                feature_codes => $6
            )
            """,
            lat,
            lon,
            country_code,
            options.max_candidates,
            options.radius_km,
            options.feature_codes,
        )
    return reverse_response_from_records(records, lat, lon, country_code, item_id=item_id)


async def reverse_many(
    pool: asyncpg.Pool,
    items: Sequence[BatchReverseGeocodeItem],
    options: ReverseOptions,
) -> list[ReverseGeocodeResponse]:
    async with pool.acquire() as connection:
        rows = await connection.fetch(
            """
            WITH payload AS (
                SELECT *
                FROM jsonb_to_recordset($1::jsonb)
                    AS item(
                        ordinality int,
                        id text,
                        lat double precision,
                        lon double precision,
                        country_code text
                    )
            )
            SELECT
                p.ordinality,
                p.id,
                p.lat AS input_lat,
                p.lon AS input_lon,
                p.country_code AS input_country_code,
                r.*
            FROM payload p
            LEFT JOIN LATERAL reverse_geocode_place(
                latitude => p.lat,
                longitude => p.lon,
                country_code => p.country_code,
                max_candidates => $2,
                radius_km => $3,
                feature_codes => $4
            ) r ON true
            ORDER BY p.ordinality, r.distance_km NULLS LAST
            """,
            [
                {
                    "ordinality": index,
                    "id": None if item.id is None else str(item.id),
                    "lat": item.lat,
                    "lon": item.lon,
                    "country_code": item.country_code,
                }
                for index, item in enumerate(items)
            ],
            options.max_candidates,
            options.radius_km,
            options.feature_codes,
        )

    grouped: dict[int, list[dict[str, Any]]] = {index: [] for index in range(len(items))}
    metadata: dict[int, dict[str, Any]] = {
        index: {
            "id": None if item.id is None else str(item.id),
            "lat": item.lat,
            "lon": item.lon,
            "country_code": item.country_code,
        }
        for index, item in enumerate(items)
    }
    for row in rows:
        index = row["ordinality"]
        if row["geonameid"] is None:
            continue
        grouped[index].append(
            {
                key: row[key]
                for key in (
                    "geonameid",
                    "name",
                    "country_code",
                    "admin1_code",
                    "admin2_code",
                    "lat",
                    "lon",
                    "feature_code",
                    "population",
                    "distance_km",
                )
            }
        )

    results: list[ReverseGeocodeResponse] = []
    for index in range(len(items)):
        candidates = [ReverseCandidate(**record) for record in grouped[index]]
        meta = metadata[index]
        results.append(
            ReverseGeocodeResponse(
                id=meta["id"],
                input_lat=meta["lat"],
                input_lon=meta["lon"],
                country_code=meta["country_code"],
                best=candidates[0] if candidates else None,
                candidates=candidates,
            )
        )
    return results
