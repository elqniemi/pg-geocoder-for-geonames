#!/usr/bin/env bash

if [ -t 1 ] && command -v tput >/dev/null 2>&1; then
  _bold="$(tput bold || true)"
  _dim="$(tput dim || true)"
  _green="$(tput setaf 2 || true)"
  _blue="$(tput setaf 4 || true)"
  _yellow="$(tput setaf 3 || true)"
  _red="$(tput setaf 1 || true)"
  _reset="$(tput sgr0 || true)"
else
  _bold=""
  _dim=""
  _green=""
  _blue=""
  _yellow=""
  _red=""
  _reset=""
fi

_log_start_epoch="$(date +%s)"

log_time() {
  date +"%H:%M:%S"
}

log_elapsed() {
  local start="${1:-$_log_start_epoch}"
  local now
  now="$(date +%s)"
  printf "%02d:%02d:%02d" $(((now - start) / 3600)) $((((now - start) % 3600) / 60)) $(((now - start) % 60))
}

log_duration() {
  local seconds="${1:-0}"
  printf "%02d:%02d:%02d" $((seconds / 3600)) $(((seconds % 3600) / 60)) $((seconds % 60))
}

log_section() {
  printf "\n%s== %s ==%s %s%s%s\n" "$_bold$_blue" "$1" "$_reset" "$_dim" "$(log_time)" "$_reset"
}

log_step() {
  printf "%s[%s]%s %s\n" "$_dim" "$(log_time)" "$_reset" "$1"
}

log_ok() {
  printf "%s[ok]%s %s %s(%s)%s\n" "$_green" "$_reset" "$1" "$_dim" "$(log_elapsed "${2:-$_log_start_epoch}")" "$_reset"
}

log_warn() {
  printf "%s[warn]%s %s\n" "$_yellow" "$_reset" "$1" >&2
}

log_error() {
  printf "%s[error]%s %s\n" "$_red" "$_reset" "$1" >&2
}

log_metric() {
  printf "  %s%-28s%s %s\n" "$_dim" "$1" "$_reset" "$2"
}

run_timed() {
  local label="$1"
  shift
  local start
  start="$(date +%s)"
  log_step "$label"
  "$@"
  log_ok "$label" "$start"
}

psql_exec() {
  docker compose exec -T db psql -U "$DB_USER" -d "$DB_NAME" -v ON_ERROR_STOP=1 "$@"
}

psql_quiet() {
  psql_exec -qAt "$@"
}

print_sql_metrics() {
  local sql="$1"
  psql_quiet -c "$sql" | while IFS=$'|' read -r label value; do
    [ -n "${label:-}" ] && log_metric "$label" "$value"
  done
}
