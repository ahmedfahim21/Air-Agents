set role authenticated;
select test.eq('clients cannot access service API', test.denied($$select public."airData"(null,'activity','{}')$$),true);
select test.eq('clients cannot claim', test.denied($$select public."airHook"('{}',1,'')$$),true);
reset role;
set role service_role;
do $$
declare
  alice uuid:=test.id('alice'); bob uuid:=test.id('bob');
  p jsonb:='{"phase":"review","invocationId":"i","ownerId":"alice","botId":"bot","runId":"r","origin":"background","tool":"gmail","arguments":{"to":"a"},"connectionId":"c","toolVersion":"v"}';
  result jsonb; id uuid; before public.actions; after public.actions; challenge jsonb; device jsonb;
begin
  perform test.eq('unknown account',public."airHook"(p,2,'Draft'), '{"error":"unlinkedOwner"}'::jsonb);
  perform public."airSession"(alice,'alice');
  perform public."airSession"(bob,'bob');
  perform public."airData"(alice,'bots','{"bots":[{"id":"bot","name":"Inbox"}]}');
  perform public."airData"(alice,'register','{"token":"apple"}');
  perform test.eq('relay tokens',public."airData"(alice,'tokens','{}'),'["apple"]'::jsonb);
  result:=public."airHook" (p,2,'Draft');
  id:=(result->>'approvalId')::uuid;
  perform test.eq('pending',result,jsonb_build_object('approvalId',id,'decision','pending','created',true,'tokens',jsonb_build_array('apple')));
  perform test.eq('duplicate',public."airHook"(p,1,'Read'),result||'{"created":false,"tokens":[]}'::jsonb);
  perform test.eq('modified connection',public."airHook"(p||'{"connectionId":"d"}',2,'Draft'),'{"error":"invocationMismatch"}'::jsonb);
  perform test.eq('modified args',public."airHook"(p||'{"arguments":{}}',2,'Draft'),'{"error":"invocationMismatch"}'::jsonb);
  perform test.eq('early claim',public."airHook"(p||'{"phase":"claim"}',2,'Draft')->>'decision','deny');
  perform test.eq('private',public."airData"(bob,'action',jsonb_build_object('id',id)),'{"error":"notFound"}'::jsonb);
  select * into before from public.actions where actions.id=(result->>'approvalId')::uuid;
  perform test.eq('pending in inbox',(select count(*) from jsonb_array_elements(public."airData"(alice,'approvals','{}')) x where x->>'id'=id::text and x->>'agentName'='Inbox'),1::bigint);
  perform test.eq('answer',public."airData"(alice,'answer',jsonb_build_object('id',id,'argsHash',before."argsHash",'answer','approved','surface','nod')),'{"status":"approved"}'::jsonb);
  select * into after from public.actions where actions.id=(result->>'approvalId')::uuid;
  perform test.eq('fields unchanged',test."without"(before,'status','answerSurface','answeredAt'),test."without"(after,'status','answerSurface','answeredAt'));
  perform test.eq('ready',public."airHook"(p,2,'Draft')->>'decision','allow');
  perform test.eq('claim',public."airHook"(p||'{"phase":"claim"}',2,'Draft')->>'decision','allow');
  perform test.eq('duplicate claim',public."airHook"(p||'{"phase":"claim"}',2,'Draft')->>'decision','deny');
  perform test.eq('uncertain',public."airHook"(p||'{"phase":"complete","result":"unknown"}',2,'Draft')->>'decision','allow');
  perform test.eq('late receipt',public."airHook"(p||'{"phase":"complete","result":"executed"}',2,'Draft')->>'decision','allow');
  perform test.eq('late duplicate claim',public."airHook"(p||'{"phase":"claim"}',2,'Draft')->>'decision','deny');
  perform test.eq('activity',(select x->>'status' from jsonb_array_elements(public."airData"(alice,'activity','{}')) x where x->>'id'=id::text),'executed');
  perform test.eq('cannot modify audit log',test.denied('delete from engine.events'),true);
  challenge:=public."airData"(alice,'challenge','{}')||jsonb_build_object('name','New','keyId','abcd','publicKey',encode(decode('04'||repeat('33',64),'hex'),'base64'),'voucherId',test.id('aliceDevice'));
  perform test.eq('challenge bound',public."airData"(bob,'enroll',challenge),'{"error":"invalidChallenge"}'::jsonb);
  device:=public."airData"(alice,'enroll',challenge);
  perform test.eq('enrolled',device ? 'id',true);
  perform test.eq('once',public."airData"(alice,'enroll',challenge),'{"error":"invalidChallenge"}'::jsonb);
  perform test.eq('revoke',public."airData"(alice,'revoke',jsonb_build_object('deviceId',device->'id')),'{"status":"revoked"}'::jsonb);
  perform test.eq('last device protected',public."airData"(alice,'revoke',jsonb_build_object('deviceId',test.id('aliceDevice'))),'{"error":"lastDevice"}'::jsonb);
  result:=public."airHook"(p||'{"invocationId":"second"}',2,'Draft');
  perform public."airData"(bob,'cancel','{"botId":"bot","runId":"r"}');
  perform test.eq('another owner cannot cancel',public."airHook"(p||'{"invocationId":"second"}',2,'Draft')->>'decision','pending');
  perform public."airData"(alice,'cancel','{"botId":"bot","runId":"r"}');
  perform test.eq('cancelled',public."airHook"(p||'{"invocationId":"second"}',2,'Draft')->>'decision','deny');
  perform test.eq('private settings',public."airData"(alice,'preferences','{"value":{"captions":true}}'),'{"captions":true}'::jsonb);
  perform test.eq('other owner settings',public."airData"(bob,'preferences','{}'),'{}'::jsonb);
  result:=public."airData"(alice,'publish','{"name":"Museum","description":"Art","instructions":"Guide","latitude":0,"longitude":0}');
  perform test.eq('public list',public."airData"(bob,'places','{}'),jsonb_build_array(result||'{"name":"Museum","description":"Art","latitude":0,"longitude":0,"mine":false,"instructions":"Guide"}'::jsonb));
  perform test.eq('owner only',public."airData"(bob,'unpublish',result),'{"error":"notFound"}'::jsonb);
  perform test.eq('removed',public."airData"(alice,'unpublish',result),'{"status":"removed"}'::jsonb);
end $$;
reset role;

-- Recovery can be authorized only by the database owner and binds the specific new key.
set role service_role;
select test.eq('no admin recovery through API',test.denied($$select engine."authorizeRecovery"(null,null,'')$$),true);
reset role;
do $$
declare
  uid uuid:=test.id('bob');
  challenge jsonb;
  key text:=encode(decode('04'||repeat('65',64),'hex'),'base64');
  result jsonb;
begin
  challenge:=public."airData"(uid,'challenge','{}');
  perform engine."authorizeRecovery"(uid,(challenge->>'challenge')::uuid,key);
  result:=public."airData"(uid,'enroll',challenge||jsonb_build_object('publicKey',encode(decode('04'||repeat('33',64),'hex'),'base64'),'name','Phone','keyId','r1'));
  perform test.eq('wrong replacement key refused',result,'{"error":"voucherRequired"}'::jsonb);
  challenge:=public."airData"(uid,'challenge','{}');
  perform engine."authorizeRecovery"(uid,(challenge->>'challenge')::uuid,key);
  result:=public."airData"(uid,'enroll',challenge||jsonb_build_object('publicKey',key,'name','Phone','keyId','r2'));
  perform test.eq('only replacement device is live',(select id from public.devices where "ownerId"=uid and "revokedAt" is null),(result->>'id')::uuid);
end $$;
