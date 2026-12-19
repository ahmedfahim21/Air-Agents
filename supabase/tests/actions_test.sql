-- Tests for the action state machine. Run by supabase/tests/run.sh; any failure raises and
-- stops psql. Calls are made as service_role, the only role allowed to make them.
create schema test;
grant usage on schema test to service_role, authenticated, anon;

create function test.eq(label text, actual anyelement, expected anyelement) returns void
language plpgsql as $$
begin
  -- Compared as text so row literals such as ('approved', true) can be checked directly.
  if actual::text is distinct from expected::text then
    raise exception 'FAILED %: expected %, got %', label, expected, actual;
  end if;
end $$;

-- to_jsonb of an action without the named keys: to prove nothing else changed.
create function test."without"(a public.actions, variadic keys text[]) returns jsonb
language sql as $$ select to_jsonb(a) - keys $$;

create table test.ids (name text primary key, id uuid not null);
grant select on test.ids to service_role;

insert into auth.users (id) values
  ('00000000-0000-0000-0000-00000000000a'), ('00000000-0000-0000-0000-00000000000b');
insert into test.ids values
  ('alice', '00000000-0000-0000-0000-00000000000a'), ('bob', '00000000-0000-0000-0000-00000000000b');
with a as (insert into public.agents ("ownerId", name) values ('00000000-0000-0000-0000-00000000000a', 'Inbox') returning id)
  insert into test.ids select 'aliceAgent', id from a;
with a as (insert into public.agents ("ownerId", name) values ('00000000-0000-0000-0000-00000000000b', 'Notes') returning id)
  insert into test.ids select 'bobAgent', id from a;
with d as (insert into public.devices ("ownerId", name, "publicKey") values ('00000000-0000-0000-0000-00000000000a', 'iPhone', decode('04' || repeat('11', 64), 'hex')) returning id)
  insert into test.ids select 'aliceDevice', id from d;
with d as (insert into public.devices ("ownerId", name, "publicKey", "revokedAt") values ('00000000-0000-0000-0000-00000000000a', 'Old iPhone', decode('04' || repeat('22', 64), 'hex'), now()) returning id)
  insert into test.ids select 'aliceRevokedDevice', id from d;
with d as (insert into public.devices ("ownerId", name, "publicKey") values ('00000000-0000-0000-0000-00000000000b', 'iPhone', decode('04' || repeat('33', 64), 'hex')) returning id)
  insert into test.ids select 'bobDevice', id from d;

create function test.id(n text) returns uuid language sql as $$ select id from test.ids where name = n $$;

-- A fresh pending action for Alice, as the backend would create it.
create function test.pending(tier integer default 2, origin text default 'conversation') returns public.actions
language sql as $$
  select (r).action from engine."createAction"(test.id('alice'), test.id('aliceAgent'), 'gmailSend',
    '{"to": "priya@example.com", "subject": "Hi"}', 'server', tier::smallint, 'Send an email to Priya', origin) r
$$;

-- Superuser-only helper to move time for one action.
create function test.age(action uuid, col text, back interval) returns void
language plpgsql security definer as $$
begin
  execute format('update public.actions set %I = now() - $1 where id = $2', col) using back, action;
end $$;

set role service_role;

-- createAction -------------------------------------------------------------------------------
do $$
declare r record; a public.actions;
begin
  select * into r from engine."createAction"(test.id('alice'), test.id('aliceAgent'), 'gmailSend',
    '{"to": "priya@example.com", "subject": "Hi"}', 'server', 2::smallint, 'Send an email to Priya', 'conversation');
  a := r.action;
  perform test.eq('create: outcome', r.outcome, 'created');
  perform test.eq('create: ownerId', a."ownerId", test.id('alice'));
  perform test.eq('create: agentId', a."agentId", test.id('aliceAgent'));
  perform test.eq('create: tool', a.tool, 'gmailSend');
  perform test.eq('create: args', a.args, '{"to": "priya@example.com", "subject": "Hi"}'::jsonb);
  perform test.eq('create: argsHash', a."argsHash",
    encode(sha256(convert_to('gmailSend' || E'\n' || '{"to": "priya@example.com", "subject": "Hi"}'::jsonb::text, 'UTF8')), 'hex'));
  perform test.eq('create: executor', a.executor, 'server');
  perform test.eq('create: tier', a.tier, 2::smallint);
  perform test.eq('create: summary', a.summary, 'Send an email to Priya');
  perform test.eq('create: origin', a.origin, 'conversation');
  perform test.eq('create: status', a.status, 'pending');
  perform test.eq('create: expires in ten minutes', a."expiresAt", a."createdAt" + interval '10 minutes');
  perform test.eq('create: nothing else set', (a."answeredAt", a."answerSurface", a."answerDeviceId", a.signature,
    a."claimedAt", a."executeDeadline", a."completedAt", a."resultDetail") is null, true);

  a := test.pending(2, 'background');
  perform test.eq('create: background waits a day', a."expiresAt", a."createdAt" + interval '24 hours');

  a := test.pending(1);
  perform test.eq('create: tier 1 is approved at once', (a.status, a."answerSurface", a."answeredAt" is not null), ('approved', 'auto', true));

  select * into r from engine."createAction"(test.id('alice'), test.id('bobAgent'), 'gmailSend', '{}', 'server', 2::smallint, 'x', 'conversation');
  perform test.eq('create: someone else''s agent', (r.outcome, r.action is null), ('agentNotOwned', true));
  perform test.eq('create: and no row was written', (select count(*) from public.actions where "agentId" = test.id('bobAgent')), 0::bigint);
end $$;

-- The hash follows the arguments, not their spelling.
do $$
declare x public.actions; y public.actions; z public.actions;
begin
  select (r.action).* into x from engine."createAction"(test.id('alice'), test.id('aliceAgent'), 't', '{"a": 1, "b": 2}', 'server', 2::smallint, 's', 'conversation') r;
  select (r.action).* into y from engine."createAction"(test.id('alice'), test.id('aliceAgent'), 't', '{"b":2,"a":1}', 'server', 2::smallint, 's', 'conversation') r;
  select (r.action).* into z from engine."createAction"(test.id('alice'), test.id('aliceAgent'), 't', '{"a": 1, "b": 3}', 'server', 2::smallint, 's', 'conversation') r;
  perform test.eq('hash: key order does not matter', x."argsHash", y."argsHash");
  perform test.eq('hash: a changed value changes it', x."argsHash" <> z."argsHash", true);
  select (r.action).* into z from engine."createAction"(test.id('alice'), test.id('aliceAgent'), 'u', '{"a": 1, "b": 2}', 'server', 2::smallint, 's', 'conversation') r;
  perform test.eq('hash: a changed tool changes it', x."argsHash" <> z."argsHash", true);
end $$;

-- answerAction -------------------------------------------------------------------------------
do $$
declare before public.actions; r record; after public.actions;
begin
  before := test.pending();
  select * into r from engine."answerAction"(test.id('alice'), before.id, before."argsHash", 'approved', 'nod');
  after := r.action;
  perform test.eq('answer: outcome', r.outcome, 'answered');
  perform test.eq('answer: status', after.status, 'approved');
  perform test.eq('answer: surface', after."answerSurface", 'nod');
  perform test.eq('answer: answeredAt set', after."answeredAt" is not null, true);
  perform test.eq('answer: only the answer fields changed',
    test."without"(after, 'status', 'answeredAt', 'answerSurface'), test."without"(before, 'status', 'answeredAt', 'answerSurface'));

  select * into r from engine."answerAction"(test.id('alice'), before.id, before."argsHash", 'denied', 'button');
  perform test.eq('answer twice: outcome', r.outcome, 'alreadyAnswered');
  perform test.eq('answer twice: row untouched', to_jsonb(r.action), to_jsonb(after));

  before := test.pending();
  select * into r from engine."answerAction"(test.id('alice'), before.id, before."argsHash", 'denied', 'shake');
  perform test.eq('deny: outcome and status', (r.outcome, (r.action).status, (r.action)."answerSurface"), ('answered', 'denied', 'shake'));

  before := test.pending();
  select * into r from engine."answerAction"(test.id('alice'), before.id, repeat('0', 64), 'approved', 'nod');
  perform test.eq('wrong hash: outcome', r.outcome, 'hashMismatch');
  perform test.eq('wrong hash: row untouched', to_jsonb(r.action), to_jsonb(before));

  select * into r from engine."answerAction"(test.id('bob'), before.id, before."argsHash", 'approved', 'nod');
  perform test.eq('another user: not found', (r.outcome, r.action is null), ('notFound', true));
  perform test.eq('another user: row untouched', (select to_jsonb(a) from public.actions a where a.id = before.id), to_jsonb(before));

  select * into r from engine."answerAction"(test.id('alice'), before.id, before."argsHash", 'approved', 'voice');
  perform test.eq('voice cannot approve', (r.outcome, r.action is null), ('voiceCannotApprove', true));
  perform test.eq('voice cannot approve: row untouched', (select to_jsonb(a) from public.actions a where a.id = before.id), to_jsonb(before));
  select * into r from engine."answerAction"(test.id('alice'), before.id, before."argsHash", 'denied', 'voice');
  perform test.eq('voice can refuse', (r.outcome, (r.action).status), ('answered', 'denied'));

  before := test.pending();
  perform test.age(before.id, 'expiresAt', interval '1 second');
  select * into r from engine."answerAction"(test.id('alice'), before.id, before."argsHash", 'approved', 'nod');
  perform test.eq('late answer: outcome and status', (r.outcome, (r.action).status), ('expired', 'expired'));
  perform test.eq('late answer: never answered', ((r.action)."answeredAt", (r.action)."answerSurface") is null, true);
  select * into r from engine."answerAction"(test.id('alice'), before.id, before."argsHash", 'approved', 'nod');
  perform test.eq('answer after expiry again', r.outcome, 'expired');

  begin
    perform engine."answerAction"(test.id('alice'), before.id, before."argsHash", 'maybe', 'nod');
    raise exception 'FAILED invalid answer was accepted';
  exception when raise_exception then
    if sqlerrm not like 'invalidAnswer%' then raise; end if;
  end;
  begin
    perform engine."answerAction"(test.id('alice'), before.id, before."argsHash", 'approved', 'wink');
    raise exception 'FAILED invalid surface was accepted';
  exception when raise_exception then
    if sqlerrm not like 'invalidSurface%' then raise; end if;
  end;
end $$;

-- Tier three -----------------------------------------------------------------------------------
do $$
declare before public.actions; r record; sig bytea := decode('3006020101020101', 'hex');
begin
  before := test.pending(3);
  select * into r from engine."answerAction"(test.id('alice'), before.id, before."argsHash", 'approved', 'button');
  perform test.eq('tier 3 without a signature', r.outcome, 'signatureRequired');
  perform test.eq('tier 3 without a signature: row untouched', to_jsonb(r.action), to_jsonb(before));

  select * into r from engine."answerAction"(test.id('alice'), before.id, before."argsHash", 'approved', 'button', test.id('aliceDevice'), null);
  perform test.eq('tier 3 with a device but no signature', r.outcome, 'signatureRequired');
  select * into r from engine."answerAction"(test.id('alice'), before.id, before."argsHash", 'approved', 'button', test.id('aliceRevokedDevice'), sig);
  perform test.eq('tier 3 with a revoked device', r.outcome, 'signatureRequired');
  select * into r from engine."answerAction"(test.id('alice'), before.id, before."argsHash", 'approved', 'button', test.id('bobDevice'), sig);
  perform test.eq('tier 3 with someone else''s device', r.outcome, 'signatureRequired');
  perform test.eq('tier 3: still pending after all that', (select to_jsonb(a) from public.actions a where a.id = before.id), to_jsonb(before));

  select * into r from engine."answerAction"(test.id('alice'), before.id, before."argsHash", 'approved', 'button', test.id('aliceDevice'), sig);
  perform test.eq('tier 3 signed: approved, device and signature kept',
    (r.outcome, (r.action).status, (r.action)."answerDeviceId", (r.action).signature), ('answered', 'approved', test.id('aliceDevice'), sig));
  perform test.eq('tier 3 signed: only the answer fields changed',
    test."without"(r.action, 'status', 'answeredAt', 'answerSurface', 'answerDeviceId', 'signature'),
    test."without"(before, 'status', 'answeredAt', 'answerSurface', 'answerDeviceId', 'signature'));

  before := test.pending(3);
  select * into r from engine."answerAction"(test.id('alice'), before.id, before."argsHash", 'denied', 'lockScreen');
  perform test.eq('tier 3 can be refused without a signature', (r.outcome, (r.action).status), ('answered', 'denied'));

  before := test.pending(2);
  select * into r from engine."answerAction"(test.id('alice'), before.id, before."argsHash", 'approved', 'nod', test.id('bobDevice'), sig);
  perform test.eq('tier 2 ignores a device that is not the owner''s',
    (r.outcome, (r.action)."answerDeviceId" is null, (r.action).signature is null), ('answered', true, true));
end $$;

-- claimAction and completeAction ----------------------------------------------------------------
do $$
declare a public.actions; before public.actions; r record;
begin
  a := test.pending();
  select * into r from engine."claimAction"(test.id('alice'), a.id);
  perform test.eq('claim while pending', (r.outcome, (r.action).status), ('notClaimable', 'pending'));
  select * into r from engine."completeAction"(test.id('alice'), a.id, 'executed');
  perform test.eq('complete while pending', (r.outcome, (r.action).status), ('notExecuting', 'pending'));

  select (x.action).* into before from engine."answerAction"(test.id('alice'), a.id, a."argsHash", 'approved', 'nod') x;
  select * into r from engine."claimAction"(test.id('bob'), a.id);
  perform test.eq('claim by another user', (r.outcome, r.action is null), ('notFound', true));

  select * into r from engine."claimAction"(test.id('alice'), a.id, 30);
  perform test.eq('claim: outcome and status', (r.outcome, (r.action).status), ('claimed', 'executing'));
  perform test.eq('claim: deadline is thirty seconds out', (r.action)."executeDeadline", (r.action)."claimedAt" + interval '30 seconds');
  perform test.eq('claim: only the claim fields changed',
    test."without"(r.action, 'status', 'claimedAt', 'executeDeadline'), test."without"(before, 'status', 'claimedAt', 'executeDeadline'));
  before := r.action;

  select * into r from engine."claimAction"(test.id('alice'), a.id);
  perform test.eq('second claim', r.outcome, 'notClaimable');
  perform test.eq('second claim: row untouched', to_jsonb(r.action), to_jsonb(before));

  select * into r from engine."completeAction"(test.id('alice'), a.id, 'executed', 'Message id 18c2');
  perform test.eq('complete: outcome, status, detail', (r.outcome, (r.action).status, (r.action)."resultDetail"), ('completed', 'executed', 'Message id 18c2'));
  perform test.eq('complete: only the result fields changed',
    test."without"(r.action, 'status', 'completedAt', 'resultDetail'), test."without"(before, 'status', 'completedAt', 'resultDetail'));
  before := r.action;
  select * into r from engine."completeAction"(test.id('alice'), a.id, 'failed', 'again');
  perform test.eq('complete twice', r.outcome, 'notExecuting');
  perform test.eq('complete twice: row untouched', to_jsonb(r.action), to_jsonb(before));
  select * into r from engine."claimAction"(test.id('alice'), a.id);
  perform test.eq('claim after execution', r.outcome, 'notClaimable');

  a := test.pending(1);
  perform engine."claimAction"(test.id('alice'), a.id);
  select * into r from engine."completeAction"(test.id('alice'), a.id, 'failed', 'Gmail refused: token revoked');
  perform test.eq('failed result', ((r.action).status, (r.action)."resultDetail"), ('failed', 'Gmail refused: token revoked'));

  a := test.pending();
  perform engine."answerAction"(test.id('alice'), a.id, a."argsHash", 'denied', 'shake');
  select * into r from engine."claimAction"(test.id('alice'), a.id);
  perform test.eq('a denied action can never be claimed', (r.outcome, (r.action).status), ('notClaimable', 'denied'));
end $$;

-- sweepActions ---------------------------------------------------------------------------------
do $$
declare stale public.actions; stuck public.actions; idle public.actions; fresh public.actions; busy public.actions; r record; s record;
begin
  stale := test.pending();
  perform test.age(stale.id, 'expiresAt', interval '1 second');

  stuck := test.pending(1);
  perform engine."claimAction"(test.id('alice'), stuck.id);
  perform test.age(stuck.id, 'executeDeadline', interval '1 second');

  idle := test.pending(1);
  perform test.age(idle.id, 'answeredAt', interval '6 minutes');

  fresh := test.pending();
  busy := test.pending(1);
  perform engine."claimAction"(test.id('alice'), busy.id);

  select * into s from engine."sweepActions"();
  perform test.eq('sweep: at least one of each', (s.expired >= 1, s.unknown >= 1, s.failed >= 1), (true, true, true));
  perform test.eq('sweep: expired', (select status from public.actions where id = stale.id), 'expired');
  perform test.eq('sweep: unknown', (select (status, "resultDetail") from public.actions where id = stuck.id), ('unknown'::text, 'No result arrived before the deadline.'::text));
  perform test.eq('sweep: never started', (select (status, "resultDetail") from public.actions where id = idle.id), ('failed'::text, 'Approved but never started.'::text));
  perform test.eq('sweep: a fresh request is left alone', (select to_jsonb(a) from public.actions a where a.id = fresh.id), to_jsonb(fresh));
  perform test.eq('sweep: work in progress is left alone', (select status from public.actions where id = busy.id), 'executing');

  select * into s from engine."sweepActions"();
  perform test.eq('sweep again: nothing left to do', (s.expired, s.unknown, s.failed), (0, 0, 0));

  select * into r from engine."claimAction"(test.id('alice'), stuck.id);
  perform test.eq('unknown is never claimed again', r.outcome, 'notClaimable');
  select * into r from engine."completeAction"(test.id('alice'), stuck.id, 'executed', 'It had gone through.');
  perform test.eq('a late result replaces unknown', (r.outcome, (r.action).status, (r.action)."resultDetail"), ('completed', 'executed', 'It had gone through.'));
end $$;

-- Privileges -----------------------------------------------------------------------------------
reset role;
create function test.denied(sql text) returns boolean language plpgsql as $$
begin
  execute sql;
  return false;
exception when insufficient_privilege then
  return true;
end $$;

set role service_role;
select test.eq('service role cannot update actions', test.denied($$update public.actions set status = 'approved'$$), true);
select test.eq('service role cannot insert actions', test.denied($$insert into public.actions ("ownerId", "agentId", tool, args, "argsHash", executor, tier, summary, origin, status, "expiresAt") select "ownerId", "agentId", tool, args, "argsHash", executor, tier, summary, origin, 'approved', now() from public.actions limit 1$$), true);
select test.eq('service role cannot delete actions', test.denied($$delete from public.actions$$), true);
select test.eq('service role can read actions', (select count(*) > 0 from public.actions), true);

reset role;
set role authenticated;
select test.eq('signed-in users cannot read actions', test.denied($$select 1 from public.actions$$), true);
select test.eq('signed-in users cannot read agents', test.denied($$select 1 from public.agents$$), true);
select test.eq('signed-in users cannot read devices', test.denied($$select 1 from public.devices$$), true);
select test.eq('signed-in users cannot create actions', test.denied($$select engine."createAction"(null, null, 't', '{}', 'server', 2::smallint, 's', 'conversation')$$), true);
select test.eq('signed-in users cannot answer', test.denied($$select engine."answerAction"(null, null, '', 'approved', 'nod')$$), true);
select test.eq('signed-in users cannot claim', test.denied($$select engine."claimAction"(null, null)$$), true);
select test.eq('signed-in users cannot complete', test.denied($$select engine."completeAction"(null, null, 'executed')$$), true);
select test.eq('signed-in users cannot sweep', test.denied($$select engine."sweepActions"()$$), true);
reset role;
set role anon;
select test.eq('anonymous cannot read actions', test.denied($$select 1 from public.actions$$), true);
select test.eq('anonymous cannot answer', test.denied($$select engine."answerAction"(null, null, '', 'approved', 'nod')$$), true);
reset role;
