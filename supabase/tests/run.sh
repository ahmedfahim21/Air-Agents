#!/usr/bin/env bash
# Runs the database tests against the Postgres named by the usual PG* variables. The database
# must be empty: this applies the Supabase stand-in, every migration, then the tests.
set -euo pipefail
cd "$(dirname "$0")/.."

sql() { psql -X -q -v ON_ERROR_STOP=1 "$@"; }

sql -f tests/prelude.sql
for migration in migrations/*.sql; do sql -f "$migration"; done
sql -f tests/actions_test.sql >/dev/null
echo "state machine: ok"
sql -f tests/runtime_test.sql >/dev/null
echo "runtime: ok"
sql -f tests/relay_test.sql >/dev/null
echo "relay: ok"

# Two sessions answer the same 200 requests at once, one approving, one refusing. Each request
# must end with exactly one answer, and exactly one session must have been told it won.
sql >/dev/null <<'SQL'
create table test.race (id uuid primary key, hash text not null);
create table test.wins (session text not null, id uuid not null);
grant select on test.race to service_role;
grant insert on test.wins to service_role;
insert into test.race select (a).id, (a)."argsHash" from (select test.pending() as a from generate_series(1, 200)) s;
SQL
answer() {
  sql >/dev/null <<SQL
set role service_role;
insert into test.wins
select '$1', r.id from test.race r, engine."answerAction"(test.id('alice'), r.id, r.hash, '$1', 'button') x
where x.outcome = 'answered';
SQL
}
answer approved & first=$!
answer denied & second=$!
wait "$first"
wait "$second"
sql -t -A <<'SQL'
select test.eq('race: every request was answered', (select count(*) from public.actions a join test.race r using (id) where a.status in ('approved', 'denied')), 200::bigint);
select test.eq('race: one winner per request', (select count(*) from test.wins), 200::bigint);
select test.eq('race: no request has two winners', (select count(distinct id) from test.wins), 200::bigint);
select test.eq('race: the stored answer is the winner''s', (select count(*) from test.wins w join public.actions a using (id) where a.status = w.session), 200::bigint);
select 'race: ok (' || (select count(*) from test.wins where session = 'approved') || ' approved, ' || (select count(*) from test.wins where session = 'denied') || ' denied)';
SQL

(cd functions && deno run --allow-run=psql air/integration.ts)
