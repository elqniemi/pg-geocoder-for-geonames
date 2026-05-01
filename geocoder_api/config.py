from dataclasses import dataclass
from os import getenv


@dataclass(frozen=True)
class Settings:
    database_url: str
    pool_min_size: int = 1
    pool_max_size: int = 10
    statement_timeout_ms: int = 10_000


def get_settings() -> Settings:
    database_url = getenv("DATABASE_URL")
    if not database_url:
        user = getenv("POSTGRES_USER", "geocoder")
        password = getenv("POSTGRES_PASSWORD", "geocoder")
        host = getenv("POSTGRES_HOST", "localhost")
        port = getenv("POSTGRES_PORT", "5432")
        database = getenv("POSTGRES_DB", "geocoder")
        database_url = f"postgresql://{user}:{password}@{host}:{port}/{database}"

    return Settings(
        database_url=database_url,
        pool_min_size=int(getenv("DB_POOL_MIN_SIZE", "1")),
        pool_max_size=int(getenv("DB_POOL_MAX_SIZE", "10")),
        statement_timeout_ms=int(getenv("DB_STATEMENT_TIMEOUT_MS", "10000")),
    )
