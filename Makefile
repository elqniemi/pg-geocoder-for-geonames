-include .env
export

COMPOSE ?= docker compose
DB_USER ?= $(if $(POSTGRES_USER),$(POSTGRES_USER),geocoder)
DB_NAME ?= $(if $(POSTGRES_DB),$(POSTGRES_DB),geocoder)

.PHONY: up down init download load-geonames load-input load-loc-cae-input match no-match-recovery psql logs reset-db

up:
	$(COMPOSE) up -d db

down:
	$(COMPOSE) down

init: up
	$(COMPOSE) exec -T db psql -U $(DB_USER) -d $(DB_NAME) -v ON_ERROR_STOP=1 -f /sql/00_extensions.sql
	$(COMPOSE) exec -T db psql -U $(DB_USER) -d $(DB_NAME) -v ON_ERROR_STOP=1 -f /sql/01_schema.sql
	$(COMPOSE) exec -T db psql -U $(DB_USER) -d $(DB_NAME) -v ON_ERROR_STOP=1 -f /sql/02_functions.sql
	$(COMPOSE) exec -T db psql -U $(DB_USER) -d $(DB_NAME) -v ON_ERROR_STOP=1 -f /sql/03_indexes.sql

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

psql:
	$(COMPOSE) exec db psql -U $(DB_USER) -d $(DB_NAME)

logs:
	$(COMPOSE) logs -f db

reset-db:
	$(COMPOSE) down -v
