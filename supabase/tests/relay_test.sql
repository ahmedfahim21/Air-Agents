set role service_role;
do $$
declare
  alice uuid := test.id('alice');
  bob uuid := test.id('bob');
  channel text := repeat('a',64);
  id uuid := gen_random_uuid();
  request text := repeat('r',48);
  answer text := repeat('y',48);
  result jsonb;
begin
  result := public."relayMessage"(alice,channel,id,request);
  perform test.eq('relay insert', result, jsonb_build_object('id',id,'answer',null,'expiresAt',now()+interval '2 minutes'));
  perform test.eq('relay duplicate', public."relayMessage"(alice,channel,id,request),null::jsonb);
  perform test.eq('relay private',public."relayMessage"(bob,channel),'[]'::jsonb);
  perform test.eq('relay other pair',public."relayMessage"(alice,repeat('b',64)),'[]'::jsonb);
  perform test.eq('relay wrong owner',public."relayMessage"(bob,channel,id,null,answer),null::jsonb);
  perform test.eq('relay list',public."relayMessage"(alice,channel),
    jsonb_build_array(result - 'answer' || jsonb_build_object('request',request)));
  perform test.eq('relay answer',public."relayMessage"(alice,channel,id,null,answer), result || jsonb_build_object('answer',answer));
  perform test.eq('relay answer once',public."relayMessage"(alice,channel,id,null,request),null::jsonb);
  perform test.eq('relay read',public."relayMessage"(alice,channel,id), result || jsonb_build_object('answer',answer));
  perform test.eq('relay removed',public."relayMessage"(alice,channel),'[]'::jsonb);
end $$;
reset role;
set role authenticated;
select test.eq('relay cannot read directly',test.denied($$select public."relayMessage"(null,null)$$),true);
reset role;
