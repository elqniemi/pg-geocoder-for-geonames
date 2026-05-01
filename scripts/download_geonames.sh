#!/usr/bin/env bash
set -euo pipefail

if [ -f .env ]; then
  set -a
  . ./.env
  set +a
fi

mkdir -p data/raw
. "$(dirname "$0")/lib/logging.sh"

log_section "Download GeoNames"

run_timed "Download allCountries.zip" \
  curl -fL --continue-at - \
    --output data/raw/allCountries.zip \
    https://download.geonames.org/export/dump/allCountries.zip

run_timed "Download alternateNamesV2.zip" \
  curl -fL --continue-at - \
    --output data/raw/alternateNamesV2.zip \
    https://download.geonames.org/export/dump/alternateNamesV2.zip

log_section "Downloaded Files"
log_metric "allCountries.zip" "$(du -h data/raw/allCountries.zip | awk '{print $1}')"
log_metric "alternateNamesV2.zip" "$(du -h data/raw/alternateNamesV2.zip | awk '{print $1}')"
log_ok "GeoNames downloads ready"
