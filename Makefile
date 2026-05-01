-include .env
export

COMPOSE ?= docker compose
DB_USER ?= $(if $(POSTGRES_USER),$(POSTGRES_USER),geocoder)
DB_NAME ?= $(if $(POSTGRES_DB),$(POSTGRES_DB),geocoder)

.PHONY: up down init download load-geonames load-input load-loc-cae-input match no-match-recovery api api-dev psql logs reset-db

up:
	$(COMPOSE) up -d db

down:
	$(COMPOSE) down

init: up
	./scripts/init_db.sh

download:
	./scripts/download_geonames.sh

load-geonames: init
	./scripts/load_geonames.sh

force-load-geonames: init
	./scripts/load_geonames.sh --force

load-input:
	@test -n "$(CSV)" || (echo "Usage: make load-input CSV=data/input/places.csv" && exit 2)
	./scripts/load_input_csv.sh "$(CSV)"

load-loc-cae-input:
	./scripts/load_loc_cae_input.sh "$(if $(CSV),$(CSV),data/01_loc_cae_win_2023_2019_pregeocoding.csv)"

match:
	./scripts/run_match.sh

no-match-recovery:
	./scripts/run_no_match_recovery.sh

api: init
	$(COMPOSE) up -d api

api-dev: init
	uv run uvicorn geocoder_api.main:app --reload --host 0.0.0.0 --port $${API_PORT:-8000}

psql:
	$(COMPOSE) exec db psql -U $(DB_USER) -d $(DB_NAME)

logs:
	$(COMPOSE) logs -f db

reset-db:
	$(COMPOSE) down -v
