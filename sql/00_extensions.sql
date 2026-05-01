CREATE EXTENSION IF NOT EXISTS unaccent;
CREATE EXTENSION IF NOT EXISTS pg_trgm;
CREATE EXTENSION IF NOT EXISTS btree_gin;

-- The Docker image includes pgvector. The core matcher does not depend on it,
-- but enabling it here keeps the optional vector fallback ready.
CREATE EXTENSION IF NOT EXISTS vector;

