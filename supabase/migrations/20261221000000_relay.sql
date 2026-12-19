-- Ciphertext mailbox. Neither tool inputs nor pairing keys pass through the API.
create table engine."relayMessages" (
  "ownerId" uuid not null references auth.users on delete cascade,
  channel text not null check (channel ~ '^[a-f0-9]{64}$'),
  id uuid not null,
  request text not null check (length(request) between 40 and 131072),
  answer text check (length(answer) between 40 and 512),
  "expiresAt" timestamptz not null,
  primary key ("ownerId", channel, id)
);
create index "relayExpiry" on engine."relayMessages" ("expiresAt");

create function public."relayMessage"(
  "ownerId" uuid, channel text, id uuid default null,
  request text default null, answer text default null
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  rowData engine."relayMessages";
begin
  delete from engine."relayMessages" m where m."expiresAt" <= clock_timestamp();
  if request is not null then
    insert into engine."relayMessages" values ($1, $2, $3, $4, null, now() + interval '2 minutes')
    on conflict do nothing returning * into rowData;
  elsif answer is not null then
    update engine."relayMessages" m set answer = $5
      where m."ownerId" = $1 and m.channel = $2 and m.id = $3
      and m.answer is null and m."expiresAt" > clock_timestamp()
    returning * into rowData;
  elsif id is not null then
    select * into rowData from engine."relayMessages" m
      where m."ownerId" = $1 and m.channel = $2 and m.id = $3;
  else
    return coalesce((select jsonb_agg(item order by item."expiresAt") from (
      select m.id, m.request, m."expiresAt" from engine."relayMessages" m
      where m."ownerId" = $1 and m.channel = $2 and m.answer is null
      order by m."expiresAt" limit 25
    ) item), '[]'::jsonb);
  end if;
  if not found then return null; end if;
  return jsonb_build_object('id',rowData.id,'answer',rowData.answer,'expiresAt',rowData."expiresAt");
end $$;
revoke all on function public."relayMessage"(uuid,text,uuid,text,text) from public, authenticated, anon;
grant execute on function public."relayMessage"(uuid,text,uuid,text,text) to service_role;
