from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from typing import Annotated

import asyncpg
from fastapi import Depends, FastAPI, HTTPException, Query, Request

from geocoder_api.config import Settings, get_settings
from geocoder_api.db import (
    create_pool,
    geocode_many,
    geocode_one,
    normalize_many,
    normalize_one,
    reverse_many,
    reverse_one,
)
from geocoder_api.models import (
    BatchGeocodeRequest,
    BatchGeocodeResponse,
    BatchNormalizeRequest,
    BatchNormalizeResponse,
    BatchReverseGeocodeRequest,
    BatchReverseGeocodeResponse,
    ForwardOptions,
    GeocodeRequest,
    GeocodeResponse,
    HealthResponse,
    NormalizeRequest,
    NormalizeResponse,
    ReverseGeocodeRequest,
    ReverseGeocodeResponse,
    ReverseOptions,
)


@asynccontextmanager
async def lifespan(app: FastAPI) -> AsyncIterator[None]:
    settings = get_settings()
    app.state.settings = settings
    app.state.pool = await create_pool(settings)
    try:
        yield
    finally:
        await app.state.pool.close()


app = FastAPI(
    title="GeoNames PostgreSQL Geocoder",
    summary="Fast place-name and reverse geocoding backed by PostgreSQL, pg_trgm, and GeoNames.",
    description=(
        "This service provides deterministic GeoNames populated-place geocoding. "
        "It supports single forward lookup, forward batch lookup, single reverse lookup, "
        "and reverse batch lookup. Swagger UI is available at /docs and OpenAPI JSON "
        "at /openapi.json."
    ),
    version="0.1.0",
    lifespan=lifespan,
)


def get_pool(request: Request) -> asyncpg.Pool:
    return request.app.state.pool


def get_app_settings(request: Request) -> Settings:
    return request.app.state.settings


def db_error(error: Exception) -> HTTPException:
    return HTTPException(
        status_code=503,
        detail={"message": "Database query failed", "error": str(error)},
    )


@app.get("/", include_in_schema=False)
async def root() -> dict[str, str]:
    return {
        "service": "GeoNames PostgreSQL Geocoder",
        "docs": "/docs",
        "health": "/health",
    }


@app.get("/health", response_model=HealthResponse, tags=["health"])
async def health(
    pool: Annotated[asyncpg.Pool, Depends(get_pool)],
    settings: Annotated[Settings, Depends(get_app_settings)],
) -> HealthResponse:
    try:
        async with pool.acquire() as connection:
            row = await connection.fetchrow(
                """
                SELECT
                    (SELECT reltuples::bigint FROM pg_class WHERE oid = 'geoname_raw'::regclass)
                        AS geoname_rows,
                    (SELECT reltuples::bigint FROM pg_class WHERE oid = 'city_name_index'::regclass)
                        AS city_index_rows
                """
            )
    except Exception as exc:  # pragma: no cover - exercised against a live database
        return HealthResponse(
            status="degraded",
            database="unavailable",
            details={"error": str(exc), "database_url_configured": bool(settings.database_url)},
        )

    return HealthResponse(
        status="ok",
        database="ok",
        geoname_rows=row["geoname_rows"],
        city_index_rows=row["city_index_rows"],
    )


@app.get("/v1/geocode", response_model=GeocodeResponse, tags=["forward geocoding"])
async def geocode_get(
    pool: Annotated[asyncpg.Pool, Depends(get_pool)],
    query: Annotated[str, Query(min_length=1, examples=["Amsterdam"])],
    country_code: Annotated[str | None, Query(min_length=2, max_length=3, examples=["NL"])] = None,
    max_candidates: Annotated[int, Query(ge=1, le=100)] = 10,
    min_similarity: Annotated[float, Query(ge=0.0, le=1.0)] = 0.50,
    allow_global_fuzzy: bool = False,
) -> GeocodeResponse:
    options = ForwardOptions(
        max_candidates=max_candidates,
        min_similarity=min_similarity,
        allow_global_fuzzy=allow_global_fuzzy,
    )
    try:
        return await geocode_one(pool, query, country_code, options)
    except Exception as exc:
        raise db_error(exc) from exc


@app.post("/v1/geocode", response_model=GeocodeResponse, tags=["forward geocoding"])
async def geocode_post(
    request: GeocodeRequest,
    pool: Annotated[asyncpg.Pool, Depends(get_pool)],
) -> GeocodeResponse:
    try:
        return await geocode_one(pool, request.query, request.country_code, request.options)
    except Exception as exc:
        raise db_error(exc) from exc


@app.post("/v1/geocode/batch", response_model=BatchGeocodeResponse, tags=["forward geocoding"])
async def geocode_batch(
    request: BatchGeocodeRequest,
    pool: Annotated[asyncpg.Pool, Depends(get_pool)],
) -> BatchGeocodeResponse:
    try:
        return BatchGeocodeResponse(
            results=await geocode_many(pool, request.items, request.options)
        )
    except Exception as exc:
        raise db_error(exc) from exc


@app.get("/v1/normalize", response_model=NormalizeResponse, tags=["normalization"])
async def normalize_get(
    pool: Annotated[asyncpg.Pool, Depends(get_pool)],
    query: Annotated[str, Query(min_length=1, examples=["Alton, Hampshire"])],
) -> NormalizeResponse:
    try:
        return await normalize_one(pool, query)
    except Exception as exc:
        raise db_error(exc) from exc


@app.post("/v1/normalize", response_model=NormalizeResponse, tags=["normalization"])
async def normalize_post(
    request: NormalizeRequest,
    pool: Annotated[asyncpg.Pool, Depends(get_pool)],
) -> NormalizeResponse:
    try:
        return await normalize_one(pool, request.query)
    except Exception as exc:
        raise db_error(exc) from exc


@app.post(
    "/v1/normalize/batch",
    response_model=BatchNormalizeResponse,
    tags=["normalization"],
)
async def normalize_batch(
    request: BatchNormalizeRequest,
    pool: Annotated[asyncpg.Pool, Depends(get_pool)],
) -> BatchNormalizeResponse:
    try:
        return BatchNormalizeResponse(results=await normalize_many(pool, request.items))
    except Exception as exc:
        raise db_error(exc) from exc


@app.get("/v1/reverse", response_model=ReverseGeocodeResponse, tags=["reverse geocoding"])
async def reverse_get(
    pool: Annotated[asyncpg.Pool, Depends(get_pool)],
    lat: Annotated[float, Query(ge=-90.0, le=90.0, examples=[52.3676])],
    lon: Annotated[float, Query(ge=-180.0, le=180.0, examples=[4.9041])],
    country_code: Annotated[str | None, Query(min_length=2, max_length=3, examples=["NL"])] = None,
    radius_km: Annotated[float, Query(gt=0.0, le=1000.0)] = 50.0,
    max_candidates: Annotated[int, Query(ge=1, le=100)] = 10,
    feature_codes: Annotated[list[str] | None, Query()] = None,
) -> ReverseGeocodeResponse:
    options = ReverseOptions(
        radius_km=radius_km,
        max_candidates=max_candidates,
        feature_codes=feature_codes,
    )
    try:
        return await reverse_one(pool, lat, lon, country_code, options)
    except Exception as exc:
        raise db_error(exc) from exc


@app.post("/v1/reverse", response_model=ReverseGeocodeResponse, tags=["reverse geocoding"])
async def reverse_post(
    request: ReverseGeocodeRequest,
    pool: Annotated[asyncpg.Pool, Depends(get_pool)],
) -> ReverseGeocodeResponse:
    try:
        return await reverse_one(
            pool,
            request.lat,
            request.lon,
            request.country_code,
            request.options,
        )
    except Exception as exc:
        raise db_error(exc) from exc


@app.post(
    "/v1/reverse/batch",
    response_model=BatchReverseGeocodeResponse,
    tags=["reverse geocoding"],
)
async def reverse_batch(
    request: BatchReverseGeocodeRequest,
    pool: Annotated[asyncpg.Pool, Depends(get_pool)],
) -> BatchReverseGeocodeResponse:
    try:
        return BatchReverseGeocodeResponse(
            results=await reverse_many(pool, request.items, request.options)
        )
    except Exception as exc:
        raise db_error(exc) from exc
