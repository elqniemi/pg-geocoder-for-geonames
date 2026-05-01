from typing import Any

from pydantic import BaseModel, Field, field_validator


class ForwardOptions(BaseModel):
    max_candidates: int = Field(default=10, ge=1, le=100)
    min_similarity: float = Field(default=0.50, ge=0.0, le=1.0)
    auto_accept_score: float = Field(default=0.92, ge=0.0, le=1.0)
    auto_accept_margin: float = Field(default=0.08, ge=0.0, le=1.0)
    review_score: float = Field(default=0.80, ge=0.0, le=1.0)
    allow_global_fuzzy: bool = Field(
        default=False,
        description=(
            "Allow fuzzy matching without a country code. Exact global matches are always allowed; "
            "global fuzzy search is broader and more expensive."
        ),
    )


class ReverseOptions(BaseModel):
    max_candidates: int = Field(default=10, ge=1, le=100)
    radius_km: float = Field(default=50.0, gt=0.0, le=1000.0)
    feature_codes: list[str] | None = Field(
        default=None,
        description=(
            "Optional GeoNames populated-place feature-code filter, "
            "for example PPL or PPLC."
        ),
    )

    @field_validator("feature_codes")
    @classmethod
    def normalize_feature_codes(cls, value: list[str] | None) -> list[str] | None:
        if value is None:
            return None
        normalized = [item.strip().upper() for item in value if item and item.strip()]
        return normalized or None


class GeocodeRequest(BaseModel):
    query: str = Field(min_length=1, examples=["Amsterdam"])
    country_code: str | None = Field(default=None, min_length=2, max_length=3, examples=["NL"])
    options: ForwardOptions = Field(default_factory=ForwardOptions)


class BatchGeocodeItem(BaseModel):
    id: str | int | None = Field(
        default=None,
        description="Caller-supplied identifier echoed back.",
    )
    query: str = Field(min_length=1, examples=["Munich"])
    country_code: str | None = Field(default=None, min_length=2, max_length=3, examples=["DE"])


class BatchGeocodeRequest(BaseModel):
    items: list[BatchGeocodeItem] = Field(min_length=1, max_length=1000)
    options: ForwardOptions = Field(default_factory=ForwardOptions)


class Candidate(BaseModel):
    geonameid: int
    name: str
    country_code: str | None = None
    lat: float | None = None
    lon: float | None = None
    feature_code: str | None = None
    population: int | None = None
    matched_name: str | None = None
    input_variant: str | None = None
    input_variant_source: str | None = None
    language: str | None = None
    name_source: str | None = None
    name_similarity: float | None = None
    final_score: float | None = None


class GeocodeResponse(BaseModel):
    id: str | int | None = None
    input_query: str
    country_code: str | None = None
    best_geonameid: int | None = None
    best_name: str | None = None
    matched_name: str | None = None
    best_lat: float | None = None
    best_lon: float | None = None
    best_feature_code: str | None = None
    best_population: int | None = None
    best_language: str | None = None
    best_match_type: str
    best_score: float | None = None
    second_best_score: float | None = None
    score_margin: float | None = None
    candidate_count: int
    candidates: list[Candidate] = Field(default_factory=list)
    needs_review: bool


class BatchGeocodeResponse(BaseModel):
    results: list[GeocodeResponse]


class NormalizeRequest(BaseModel):
    query: str = Field(min_length=1, examples=["  São-Paulo, SP  "])


class BatchNormalizeItem(BaseModel):
    id: str | int | None = Field(
        default=None,
        description="Caller-supplied identifier echoed back.",
    )
    query: str = Field(min_length=1, examples=["Alton, Hampshire"])


class BatchNormalizeRequest(BaseModel):
    items: list[BatchNormalizeItem] = Field(min_length=1, max_length=1000)


class NormalizeVariant(BaseModel):
    variant_raw: str
    variant_norm: str
    variant_source: str
    variant_weight: float


class NormalizeResponse(BaseModel):
    id: str | int | None = None
    input_query: str
    normalized: str | None = None
    variants: list[NormalizeVariant] = Field(default_factory=list)


class BatchNormalizeResponse(BaseModel):
    results: list[NormalizeResponse]


class ReverseGeocodeRequest(BaseModel):
    lat: float = Field(ge=-90.0, le=90.0, examples=[52.3676])
    lon: float = Field(ge=-180.0, le=180.0, examples=[4.9041])
    country_code: str | None = Field(default=None, min_length=2, max_length=3, examples=["NL"])
    options: ReverseOptions = Field(default_factory=ReverseOptions)


class BatchReverseGeocodeItem(BaseModel):
    id: str | int | None = Field(
        default=None,
        description="Caller-supplied identifier echoed back.",
    )
    lat: float = Field(ge=-90.0, le=90.0)
    lon: float = Field(ge=-180.0, le=180.0)
    country_code: str | None = Field(default=None, min_length=2, max_length=3)


class BatchReverseGeocodeRequest(BaseModel):
    items: list[BatchReverseGeocodeItem] = Field(min_length=1, max_length=1000)
    options: ReverseOptions = Field(default_factory=ReverseOptions)


class ReverseCandidate(BaseModel):
    geonameid: int
    name: str
    country_code: str | None = None
    admin1_code: str | None = None
    admin2_code: str | None = None
    lat: float
    lon: float
    feature_code: str | None = None
    population: int | None = None
    distance_km: float


class ReverseGeocodeResponse(BaseModel):
    id: str | int | None = None
    input_lat: float
    input_lon: float
    country_code: str | None = None
    best: ReverseCandidate | None = None
    candidates: list[ReverseCandidate] = Field(default_factory=list)


class BatchReverseGeocodeResponse(BaseModel):
    results: list[ReverseGeocodeResponse]


class HealthResponse(BaseModel):
    status: str
    database: str
    city_index_rows: int | None = None
    geoname_rows: int | None = None
    details: dict[str, Any] = Field(default_factory=dict)
