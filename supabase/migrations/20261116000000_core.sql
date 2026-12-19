-- Agents, devices and actions.
--
-- An action is one thing an agent wants to do. Its row is both the approval request and the
-- activity log entry. The state machine:
--
--   createAction ──> pending ──answerAction──> approved ──claimAction──> executing ──completeAction──> executed
--        │              │            └───────> denied                        │                    └──> failed
--        │              └──(past expiresAt)──> expired                       └──(past deadline)──> unknown ──completeAction──> executed | failed
--        └─(tier 1)──────────────────────────> approved
--
-- Rows in `actions` change only through the functions in the `engine` schema, each of which is
-- one conditional UPDATE, so a late answer, a second answer, an answer for different arguments
-- and a second execution are all impossible rather than merely checked for. Only the service
-- role may call them; nobody, the service role included, may write the table directly.
--
-- Names are camelCase throughout, so identifiers are quoted.

create table public.agents (
  id          uuid primary key default gen_random_uuid(),
  "ownerId"   uuid not null references auth.users (id) on delete cascade,
  name        text not null check (char_length(name) between 1 and 60),
  "createdAt" timestamptz not null default now()
);
create index "agentsOwnerIdx" on public.agents ("ownerId");

-- A phone that may sign tier-three approvals. `publicKey` is the X9.63 form iOS exports.
create table public.devices (
  id          uuid primary key default gen_random_uuid(),
  "ownerId"   uuid not null references auth.users (id) on delete cascade,
  name        text not null check (char_length(name) between 1 and 60),
  "publicKey" bytea not null check (octet_length("publicKey") = 65),
  "createdAt" timestamptz not null default now(),
  "revokedAt" timestamptz
);
create index "devicesOwnerIdx" on public.devices ("ownerId");

create table public.actions (
  id                uuid primary key default gen_random_uuid(),
  "ownerId"         uuid not null references auth.users (id) on delete cascade,
  "agentId"         uuid not null references public.agents (id) on delete cascade,
  tool              text not null check (char_length(tool) between 1 and 80),
  args              jsonb not null check (jsonb_typeof(args) = 'object'),
  -- SHA-256 of the tool name and the arguments as stored. An answer must quote it.
  "argsHash"        text not null,
  -- Who carries it out once approved: the backend, or the phone against a claim.
  executor          text not null check (executor in ('server', 'device')),
  -- 1 read (runs unasked), 2 reversible write (nod), 3 irreversible or external (Face ID).
  tier              smallint not null check (tier in (1, 2, 3)),
  -- The sentence the user hears and sees. Written by the backend from the arguments.
  summary           text not null check (char_length(summary) between 1 and 500),
  origin            text not null check (origin in ('conversation', 'background')),
  status            text not null check (status in
                      ('pending', 'approved', 'denied', 'expired', 'executing', 'executed', 'failed', 'unknown')),
  "createdAt"       timestamptz not null default now(),
  "expiresAt"       timestamptz not null,
  "answeredAt"      timestamptz,
  "answerSurface"   text check ("answerSurface" in ('auto', 'nod', 'shake', 'button', 'lockScreen', 'voice')),
  "answerDeviceId"  uuid references public.devices (id),
  signature         bytea,
  "claimedAt"       timestamptz,
  "executeDeadline" timestamptz,
  "completedAt"     timestamptz,
  "resultDetail"    text check (char_length("resultDetail") <= 2000)
);
-- The activity log, newest first.
create index "actionsOwnerCreatedIdx" on public.actions ("ownerId", "createdAt" desc);
-- What is waiting on the user, and what the sweep has to look at.
create index "actionsOpenIdx" on public.actions (status, "expiresAt")
  where status in ('pending', 'approved', 'executing');

-- Apps go through the backend's own API, never the tables: row-level security is on with no
-- policies, and the client roles hold no table privileges at all.
alter table public.agents enable row level security;
alter table public.devices enable row level security;
alter table public.actions enable row level security;
revoke all on public.agents, public.devices, public.actions from anon, authenticated;
-- The service role skips row-level security, so the state machine is protected by privilege.
revoke insert, update, delete, truncate on public.actions from service_role;

create schema engine;
revoke all on schema engine from public;
grant usage on schema engine to service_role;

-- A new action for one of the owner's agents. Tier 1 is approved on the spot; anything else
-- waits: 10 minutes if it came from a live conversation, 24 hours from a background run.
create function engine."createAction"(
  "pOwnerId" uuid, "pAgentId" uuid, "pTool" text, "pArgs" jsonb,
  "pExecutor" text, "pTier" smallint, "pSummary" text, "pOrigin" text
) returns table (outcome text, action public.actions)
language plpgsql security definer set search_path = '' as $$
declare
  created public.actions;
begin
  if not exists (select 1 from public.agents g where g.id = "pAgentId" and g."ownerId" = "pOwnerId") then
    return query select 'agentNotOwned'::text, null::public.actions;
    return;
  end if;
  insert into public.actions as a
    ("ownerId", "agentId", tool, args, "argsHash", executor, tier, summary, origin, status,
     "expiresAt", "answeredAt", "answerSurface")
  values
    ("pOwnerId", "pAgentId", "pTool", "pArgs",
     encode(sha256(convert_to("pTool" || E'\n' || "pArgs"::text, 'UTF8')), 'hex'),
     "pExecutor", "pTier", "pSummary", "pOrigin",
     case when "pTier" = 1 then 'approved' else 'pending' end,
     now() + case when "pOrigin" = 'background' then interval '24 hours' else interval '10 minutes' end,
     case when "pTier" = 1 then now() end,
     case when "pTier" = 1 then 'auto' end)
  returning a.* into created;
  return query select 'created'::text, created;
end $$;

-- The user's answer. Succeeds only for a pending, unexpired action of this owner, quoting the
-- hash it was shown. Approving tier 3 also needs a signature from one of the owner's live
-- devices; the backend has already verified that signature before calling. Voice can refuse
-- but never approve.
create function engine."answerAction"(
  "pOwnerId" uuid, "pActionId" uuid, "pArgsHash" text, "pAnswer" text, "pSurface" text,
  "pDeviceId" uuid default null, "pSignature" bytea default null
) returns table (outcome text, action public.actions)
language plpgsql security definer set search_path = '' as $$
declare
  updated    public.actions;
  existing   public.actions;
  "deviceOk" boolean;
begin
  if "pAnswer" not in ('approved', 'denied') then
    raise exception 'invalidAnswer: %', "pAnswer";
  end if;
  if "pSurface" not in ('nod', 'shake', 'button', 'lockScreen', 'voice') then
    raise exception 'invalidSurface: %', "pSurface";
  end if;
  if "pAnswer" = 'approved' and "pSurface" = 'voice' then
    return query select 'voiceCannotApprove'::text, null::public.actions;
    return;
  end if;

  "deviceOk" := "pDeviceId" is not null and "pSignature" is not null and exists (
    select 1 from public.devices d
    where d.id = "pDeviceId" and d."ownerId" = "pOwnerId" and d."revokedAt" is null);

  update public.actions a
     set status = "pAnswer",
         "answeredAt" = now(),
         "answerSurface" = "pSurface",
         "answerDeviceId" = case when "deviceOk" then "pDeviceId" end,
         signature = case when "deviceOk" then "pSignature" end
   where a.id = "pActionId" and a."ownerId" = "pOwnerId"
     and a.status = 'pending' and a."expiresAt" > now()
     and a."argsHash" = "pArgsHash"
     and (a.tier < 3 or "pAnswer" = 'denied' or "deviceOk")
  returning a.* into updated;
  if found then
    return query select 'answered'::text, updated;
    return;
  end if;

  -- Nothing changed. Say why.
  update public.actions a set status = 'expired'
   where a.id = "pActionId" and a."ownerId" = "pOwnerId" and a.status = 'pending' and a."expiresAt" <= now();
  select * into existing from public.actions a where a.id = "pActionId" and a."ownerId" = "pOwnerId";
  if not found then
    return query select 'notFound'::text, null::public.actions;
  elsif existing.status = 'expired' then
    return query select 'expired'::text, existing;
  elsif existing.status <> 'pending' then
    return query select 'alreadyAnswered'::text, existing;
  elsif existing."argsHash" <> "pArgsHash" then
    return query select 'hashMismatch'::text, existing;
  else
    return query select 'signatureRequired'::text, existing;
  end if;
end $$;

-- Take an approved action for execution. Exactly one caller ever gets it. The deadline is how
-- long the executor has before the sweep calls the outcome unknown.
create function engine."claimAction"(
  "pOwnerId" uuid, "pActionId" uuid, "pDeadlineSeconds" integer default 60
) returns table (outcome text, action public.actions)
language plpgsql security definer set search_path = '' as $$
declare
  updated  public.actions;
  existing public.actions;
begin
  if "pDeadlineSeconds" not between 5 and 3600 then
    raise exception 'invalidDeadline: %', "pDeadlineSeconds";
  end if;
  update public.actions a
     set status = 'executing', "claimedAt" = now(),
         "executeDeadline" = now() + make_interval(secs => "pDeadlineSeconds")
   where a.id = "pActionId" and a."ownerId" = "pOwnerId" and a.status = 'approved'
  returning a.* into updated;
  if found then
    return query select 'claimed'::text, updated;
    return;
  end if;
  select * into existing from public.actions a where a.id = "pActionId" and a."ownerId" = "pOwnerId";
  if not found then
    return query select 'notFound'::text, null::public.actions;
  else
    return query select 'notClaimable'::text, existing;
  end if;
end $$;

-- Record how execution ended. Also accepted for an action the sweep marked unknown: the real
-- outcome arrived late, and the truth replaces the question mark.
create function engine."completeAction"(
  "pOwnerId" uuid, "pActionId" uuid, "pResult" text, "pDetail" text default null
) returns table (outcome text, action public.actions)
language plpgsql security definer set search_path = '' as $$
declare
  updated  public.actions;
  existing public.actions;
begin
  if "pResult" not in ('executed', 'failed') then
    raise exception 'invalidResult: %', "pResult";
  end if;
  update public.actions a
     set status = "pResult", "completedAt" = now(), "resultDetail" = "pDetail"
   where a.id = "pActionId" and a."ownerId" = "pOwnerId" and a.status in ('executing', 'unknown')
  returning a.* into updated;
  if found then
    return query select 'completed'::text, updated;
    return;
  end if;
  select * into existing from public.actions a where a.id = "pActionId" and a."ownerId" = "pOwnerId";
  if not found then
    return query select 'notFound'::text, null::public.actions;
  else
    return query select 'notExecuting'::text, existing;
  end if;
end $$;

-- Housekeeping, run on a schedule. Never retries anything.
--   pending past its expiry                 -> expired
--   executing past its deadline             -> unknown (it may or may not have happened)
--   approved but unclaimed for five minutes -> failed  (nothing was attempted)
create function engine."sweepActions"()
returns table (expired integer, unknown integer, failed integer)
language plpgsql security definer set search_path = '' as $$
declare
  "nExpired" integer;
  "nUnknown" integer;
  "nFailed"  integer;
begin
  update public.actions a set status = 'expired'
   where a.status = 'pending' and a."expiresAt" <= now();
  get diagnostics "nExpired" = row_count;

  update public.actions a
     set status = 'unknown', "resultDetail" = 'No result arrived before the deadline.'
   where a.status = 'executing' and a."executeDeadline" <= now();
  get diagnostics "nUnknown" = row_count;

  update public.actions a
     set status = 'failed', "completedAt" = now(), "resultDetail" = 'Approved but never started.'
   where a.status = 'approved' and a."answeredAt" <= now() - interval '5 minutes';
  get diagnostics "nFailed" = row_count;

  return query select "nExpired", "nUnknown", "nFailed";
end $$;

revoke all on all functions in schema engine from public;
grant execute on all functions in schema engine to service_role;
