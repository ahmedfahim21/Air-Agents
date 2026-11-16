#!/usr/bin/env bash
# Runs the database tests against a throwaway local Postgres, then removes it.
# Needs Postgres 15 or newer on the PATH (initdb, pg_ctl, psql).
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
data="$(mktemp -d)"
port="${TEST_DB_PORT:-54329}"
trap 'pg_ctl -D "$data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$data"' EXIT

# A fixed locale: macOS Postgres refuses to start when the shell's locale is unset or unknown.
export LC_ALL=C
initdb -D "$data" -U postgres --auth=trust --locale=C >/dev/null
pg_ctl -D "$data" -o "-p $port -c listen_addresses=127.0.0.1 -c unix_socket_directories=''" -l "$data/log" -w start >/dev/null
PGHOST=127.0.0.1 PGPORT="$port" PGUSER=postgres PGDATABASE=postgres "$root/supabase/tests/run.sh"
