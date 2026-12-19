-- Bindu IDs are opaque. Only a verified Supabase session can establish the owner mapping.
create table engine.accounts (
  "ownerId" uuid primary key references auth.users on delete cascade,
  "runtimeOwner" text not null unique,
  preferences jsonb not null default '{}'
);
alter table public.agents add column "botId" text, add unique ("ownerId","botId");
alter table public.agents drop constraint "agents_name_check";
alter table public.agents add check (char_length(name) between 1 and 120);

create table engine.invocations (
  "ownerId" uuid not null references auth.users on delete cascade,
  "invocationId" text not null,
  "actionId" uuid unique not null references public.actions on delete cascade,
  primary key ("ownerId","invocationId")
);
create table engine.events (
  id bigint generated always as identity primary key,
  "ownerId" uuid not null,
  "actionId" uuid not null,
  status text not null,
  "createdAt" timestamptz not null default now()
);
create function engine."recordEvent"() returns trigger
language plpgsql security definer set search_path='' as $$
begin
  insert into engine.events ("ownerId","actionId",status) values (new."ownerId",new.id,new.status);
  return new;
end $$;
create trigger "actionEvents" after insert or update of status on public.actions
  for each row execute function engine."recordEvent"();

create table engine.challenges (
  "recoveryPublicKey" bytea,
  id uuid primary key default gen_random_uuid(),
  "ownerId" uuid not null references auth.users on delete cascade,
  "expiresAt" timestamptz not null default now()+interval '5 minutes'
);
-- Database administrator only, after independent account recovery. Authorize
-- exactly the displayed enrollment code, never the next arbitrary enrollment.
create function engine."authorizeRecovery"("userId" uuid, challenge uuid, "publicKey" text)
returns void language plpgsql set search_path='' as $$
begin
  update engine.challenges set "recoveryPublicKey"=decode($3,'base64')
    where id=$2 and "ownerId"=$1 and "expiresAt">now() and "recoveryPublicKey" is null;
  if not found then raise exception 'Invalid or expired recovery challenge'; end if;
end $$;
revoke all on function engine."authorizeRecovery" from public,anon,authenticated,service_role;

alter table public.devices add column "attestKeyId" text unique;
create table engine.notifications (
  token text primary key,
  "ownerId" uuid not null references auth.users on delete cascade
);
create table engine.places (
  id uuid primary key default gen_random_uuid(),
  "ownerId" uuid not null references auth.users on delete cascade,
  name text not null, description text not null, instructions text not null,
  latitude float8 not null check(latitude between -90 and 90),
  longitude float8 not null check(longitude between -180 and 180)
);

-- Return full arguments only to the owner. Never send signatures or notification tokens to clients.
create function public."airSession"("userId" uuid, "runtimeOwner" text) returns jsonb
language plpgsql security definer set search_path='' as $$
begin
  insert into engine.accounts values ($1,$2,'{}') on conflict ("ownerId") do nothing;
  if not exists(select from engine.accounts a where a."ownerId"=$1 and a."runtimeOwner"=$2) then
    raise exception 'Owner mapping mismatch';
  end if;
  return '{}'::jsonb;
end $$;

-- Serialize retries for the same invocation. Compare the whole immutable request, including
-- the account, tool version and run, before revealing a decision or issuing a claim.
create function public."airHook"(payload jsonb, tier integer, summary text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  uid uuid; agent uuid; a public.actions; created boolean := false;
  decision text := 'deny'; phase text := payload->>'phase';
  args jsonb := payload - 'phase' - 'result';
  invocation text := payload->>'invocationId';
  outcome text;
begin
  select "ownerId" into uid from engine.accounts where "runtimeOwner"=payload->>'ownerId';
  if uid is null then return '{"error":"unlinkedOwner"}'; end if;
  perform pg_advisory_xact_lock(hashtextextended(uid::text || invocation,0));
  select t.* into a from engine.invocations i join public.actions t on t.id=i."actionId"
    where i."ownerId"=uid and i."invocationId"=invocation for update of t;
  if not found then
    if phase <> 'review' then return '{"error":"notFound"}'; end if;
    insert into public.agents ("ownerId","botId",name) values(uid,args->>'botId',left(args->>'botId',120))
      on conflict ("ownerId","botId") do update set "botId"=excluded."botId" returning id into agent;
    select (r.action).* into a from engine."createAction"(uid,agent,args->>'tool',args,
      'server',$2::smallint,$3,args->>'origin') r;
    if a.tool like 'browser.%' then
      update public.actions set "expiresAt"=now()+interval '5 minutes' where id=a.id returning * into a;
    end if;
    insert into engine.invocations values(uid,invocation,a.id);
    created := true;
  elsif a.args <> args then
    return '{"error":"invocationMismatch"}';
  end if;

  if a.status='pending' and a."expiresAt"<=now() then
    update public.actions set status='expired' where id=a.id returning * into a;
  elsif a.status='approved' and (a."answeredAt"<=now()-interval '5 minutes' or
    (a.tool like 'browser.%' and a."expiresAt"<=now())) then
    update public.actions set status='failed',"completedAt"=now(),"resultDetail"='Approved but never started.'
      where id=a.id returning * into a;
  end if;
  if phase='review' then
    decision := case a.status when 'approved' then 'allow' when 'pending' then 'pending' else 'deny' end;
  elsif phase='claim' and a.status='approved' then
    select r.outcome into outcome from engine."claimAction"(uid,a.id) r;
    if outcome='claimed' then decision := 'allow'; end if;
  elsif phase='complete' then
    if payload->>'result'='unknown' then
      update public.actions set status='unknown',"resultDetail"='The provider could not confirm execution.'
        where id=a.id and status='executing';
      if found or a.status='unknown' then decision := 'allow'; end if;
    elsif a.status=payload->>'result' then
      decision := 'allow';
    else
      select r.outcome into outcome from engine."completeAction"(uid,a.id,payload->>'result') r;
      if outcome='completed' then decision := 'allow'; end if;
    end if;
  end if;
  return jsonb_build_object('decision',decision,'approvalId',a.id,'created',created,
    'tokens',case when created and decision='pending' then
      (select coalesce(jsonb_agg(token),'[]') from engine.notifications where "ownerId"=uid)
      else '[]'::jsonb end);
end $$;

create function public."airData"("userId" uuid, operation text, data jsonb)
returns jsonb language plpgsql security definer set search_path='' as $$
declare
  uid uuid := $1; item uuid; a public.actions; r record; result jsonb;
  recovery bytea;
  device uuid := (data->>'deviceId')::uuid;
begin
  case operation
  when 'bots' then
    insert into public.agents ("ownerId","botId",name)
      select uid,b->>'id',b->>'name' from jsonb_array_elements(data->'bots') b
      on conflict ("ownerId","botId") do update set name=excluded.name
      where public.agents.name is distinct from excluded.name;
    return '{}';
  when 'activity','approvals' then
    perform engine."sweepActions"();
    select coalesce(jsonb_agg(to_jsonb(q) order by q."createdAt" desc),'[]') into result from (
      select t.id,g."botId",g.name as "agentName",t.tool,t.summary,t.tier,t.args,t."argsHash",t.status,
        t."expiresAt",t."createdAt",t.origin,t."resultDetail"
      from public.actions t join public.agents g on g.id=t."agentId"
      where t."ownerId"=uid and (operation='activity' or t.status='pending')
      order by t."createdAt" desc limit case when operation='activity' then 200 end
    ) q;
    return result;
  when 'cancel' then
    update public.actions set status='expired',"resultDetail"='Run cancelled.'
      where "ownerId"=uid and args->>'botId'=data->>'botId' and args->>'runId'=data->>'runId'
      and status in ('pending','approved');
    return '{}';
  when 'action' then
    select * into a from public.actions where id=(data->>'id')::uuid and "ownerId"=uid;
    if not found then return '{"error":"notFound"}'; end if;
    return jsonb_build_object('tier',a.tier,'argsHash',a."argsHash",'expiresAt',a."expiresAt");
  when 'answer' then
    select * into r from engine."answerAction"(uid,(data->>'id')::uuid,data->>'argsHash',
      data->>'answer',data->>'surface',device,decode(data->>'signature','base64'));
    if r.outcome <> 'answered' then return jsonb_build_object('error',r.outcome); end if;
    return jsonb_build_object('status',(r.action).status);
  when 'devices' then
    return (select coalesce(jsonb_agg(jsonb_build_object('id',d.id,'name',d.name,'publicKey',
      replace(encode(d."publicKey",'base64'),E'\n',''),'createdAt',d."createdAt",'revokedAt',d."revokedAt")
      order by d."createdAt"),'[]') from public.devices d where d."ownerId"=uid);
  when 'challenge' then
    delete from engine.challenges where "expiresAt"<=now();
    insert into engine.challenges ("ownerId") values(uid) returning id into item;
    return jsonb_build_object('challenge',item);
  when 'enroll' then
    perform pg_advisory_xact_lock(hashtextextended(uid::text,1));
    delete from engine.challenges where id=(data->>'challenge')::uuid and "ownerId"=uid and "expiresAt">now() returning "recoveryPublicKey" into recovery;
    if not found then return '{"error":"invalidChallenge"}'; end if;
    if recovery is not null and recovery=decode(data->>'publicKey','base64') then
      update public.devices set "revokedAt"=now() where "ownerId"=uid and "revokedAt" is null;
      delete from engine.challenges where "ownerId"=uid;
      delete from engine.notifications where "ownerId"=uid;
    elsif exists(select from public.devices where "ownerId"=uid) and not exists(
      select from public.devices where "ownerId"=uid and id=(data->>'voucherId')::uuid and "revokedAt" is null
    ) then return '{"error":"voucherRequired"}'; end if;
    insert into public.devices ("ownerId",name,"publicKey","attestKeyId")
      values(uid,data->>'name',decode(data->>'publicKey','base64'),data->>'keyId') returning id into item;
    return jsonb_build_object('id',item);
  when 'revoke' then
    perform pg_advisory_xact_lock(hashtextextended(uid::text,1));
    if not exists(select from public.devices where "ownerId"=uid and id<>device and "revokedAt" is null)
      then return '{"error":"lastDevice"}'; end if;
    update public.devices set "revokedAt"=now() where id=device and "ownerId"=uid and "revokedAt" is null;
    if not found then return '{"error":"notFound"}'; end if;
    return '{"status":"revoked"}';
  when 'tokens' then
    return (select coalesce(jsonb_agg(token),'[]') from engine.notifications where "ownerId"=uid);
  when 'register' then
    insert into engine.notifications values(data->>'token',uid)
      on conflict (token) do update set "ownerId"=excluded."ownerId";
    return '{"status":"registered"}';
  when 'unregister' then
    delete from engine.notifications where "ownerId"=uid and token=data->>'token';
    return '{"status":"removed"}';
  when 'preferences' then
    if data ? 'value' then update engine.accounts set preferences=data->'value' where "ownerId"=uid; end if;
    return (select preferences from engine.accounts where "ownerId"=uid);
  when 'publish' then
    insert into engine.places values(default,uid,data->>'name',data->>'description',data->>'instructions',
      (data->>'latitude')::float8,(data->>'longitude')::float8) returning id into item;
    return jsonb_build_object('id',item);
  when 'places' then
    return (select coalesce(jsonb_agg((to_jsonb(p)-'ownerId') ||
      jsonb_build_object('mine',p."ownerId"=uid) order by p.name),'[]') from engine.places p);
  when 'place' then
    return coalesce((select jsonb_build_object('name',name,'instructions',instructions)
      from engine.places where id=(data->>'id')::uuid),'{"error":"notFound"}');
  when 'unpublish' then
    delete from engine.places where id=(data->>'id')::uuid and "ownerId"=uid;
    if not found then return '{"error":"notFound"}'; end if;
    return '{"status":"removed"}';
  else raise exception 'Unknown operation';
  end case;
end $$;

revoke all on function public."airSession", public."airData", public."airHook" from public, anon, authenticated;
grant execute on function public."airSession", public."airData", public."airHook" to service_role;
