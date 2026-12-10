-- Rollback-only checks for admin reopen, the 5-minute payout countdown and admin refunds.
begin;
insert into private.invites values (encode(extensions.digest('refund-fixture','sha256'),'hex'),5,now()+interval '1 hour');
insert into auth.users(id,email,raw_user_meta_data) values
 ('00000000-0000-4000-8000-000000009001','rf_admin@members.multimarche.invalid','{"username":"rf_admin","invite":"refund-fixture"}'),
 ('00000000-0000-4000-8000-000000009002','rf_a@members.multimarche.invalid','{"username":"rf_a","invite":"refund-fixture"}'),
 ('00000000-0000-4000-8000-000000009003','rf_b@members.multimarche.invalid','{"username":"rf_b","invite":"refund-fixture"}'),
 ('00000000-0000-4000-8000-000000009004','rf_c@members.multimarche.invalid','{"username":"rf_c","invite":"refund-fixture"}');
insert into private.admins values ('00000000-0000-4000-8000-000000009001');
do $$
declare adm uuid:='00000000-0000-4000-8000-000000009001';a uuid:='00000000-0000-4000-8000-000000009002';b uuid:='00000000-0000-4000-8000-000000009003';c uuid:='00000000-0000-4000-8000-000000009004';
 mk uuid;ob uuid;r text;st text;pa timestamptz;bal_a numeric;bal_b numeric;bal_c numeric;acct numeric;log text:='';ok boolean;treasury0 numeric;
begin
 select balance into treasury0 from private.credit_accounts where id='treasury';
 perform set_config('request.jwt.claim.sub',a::text,true);
 mk:=private.create_market_v7('RF test AMM','y','n',now()+interval '1 day',2,false,null,'amm',.5);
 perform private.predict(mk,'yes',50,1,null,'GTC',null,0,gen_random_uuid());
 perform set_config('request.jwt.claim.sub',b::text,true);
 perform private.predict(mk,'no',30,1,null,'GTC',null,0,gen_random_uuid());
 -- votes
 r:=private.resolve_market(mk,'yes','');log:=log||' v1='||r;
 perform set_config('request.jwt.claim.sub',c::text,true);
 r:=private.resolve_market(mk,'yes','');log:=log||' v2='||r;
 select status,payout_at into st,pa from public.markets where id=mk;log:=log||' st='||st||' countdown='||round(extract(epoch from pa-now()))::text;
 -- admin reopen during countdown
 perform set_config('request.jwt.claim.sub',adm::text,true);
 perform private.admin_market(mk,'reopen','{}','test reopen');
 select status||'/'||coalesce(outcome,'null')||'/'||coalesce(payout_at::text,'null')||'/votes='||(select count(*) from public.resolution_votes where market_id=mk) into st from public.markets where id=mk;log:=log||' reopened='||st;
 -- trade again after reopen
 perform set_config('request.jwt.claim.sub',c::text,true);
 perform private.predict(mk,'yes',20,1,null,'GTC',null,0,gen_random_uuid());log:=log||' traded_after_reopen';
 -- disputed then admin settle -> pending; member vote blocked
 perform set_config('request.jwt.claim.sub',a::text,true);r:=private.resolve_market(mk,'yes','');
 perform set_config('request.jwt.claim.sub',b::text,true);r:=private.resolve_market(mk,'no','');log:=log||' dispute='||r;
 perform set_config('request.jwt.claim.sub',adm::text,true);perform private.admin_market(mk,'settle','{"outcome":"yes"}','admin yes');
 select status||'/'||outcome into st from public.markets where id=mk;log:=log||' admin_settle='||st;
 begin perform set_config('request.jwt.claim.sub',b::text,true);perform private.resolve_market(mk,'void','');log:=log||' VOTE_NOT_BLOCKED';
 exception when raise_exception then log:=log||' vote_blocked';end;
 -- countdown not due -> no payout
 perform set_config('request.jwt.claim.sub','',true);
 log:=log||' due_now='||private.finalize_due_payouts();
 update public.markets set payout_at=now()-interval '1 second' where id=mk;
 log:=log||' due_later='||private.finalize_due_payouts();
 select status into st from public.markets where id=mk;select balance into bal_a from public.wallets where user_id=a;select balance into bal_c from public.wallets where user_id=c;log:=log||' after_payout st='||st||' a='||round(bal_a,2)||' c='||round(bal_c,2);
 -- refund after payout
 perform set_config('request.jwt.claim.sub',adm::text,true);perform private.admin_market(mk,'refund','{}','test refund');
 select balance into bal_a from public.wallets where user_id=a;select balance into bal_b from public.wallets where user_id=b;select balance into bal_c from public.wallets where user_id=c;
 select balance into acct from private.credit_accounts where id='market:'||mk;
 log:=log||' refund_resolved a='||bal_a||' b='||bal_b||' c='||bal_c||' acct='||acct;
 begin perform private.admin_market(mk,'refund','{}','again');log:=log||' DOUBLE_REFUND';exception when raise_exception then log:=log||' double_blocked';end;
 -- CLOB refund while open
 perform set_config('request.jwt.claim.sub',a::text,true);
 ob:=private.create_market_v7('RF test CLOB','y','n',now()+interval '1 day',2,false,null,'clob',.5);
 perform private.place_order(ob,'yes','buy',.6,10,'GTC',null,gen_random_uuid());
 perform set_config('request.jwt.claim.sub',b::text,true);
 perform private.place_order(ob,'no','buy',.4,10,'GTC',null,gen_random_uuid());
 perform private.place_order(ob,'no','buy',.3,5,'GTC',null,gen_random_uuid()); -- resting order
 select balance into acct from private.credit_accounts where id='market:'||ob;log:=log||' clob_collateral='||acct;
 perform set_config('request.jwt.claim.sub',adm::text,true);perform private.admin_market(ob,'refund','{}','clob refund');
 select balance into bal_a from public.wallets where user_id=a;select balance into bal_b from public.wallets where user_id=b;select balance into acct from private.credit_accounts where id='market:'||ob;
 select status||'/'||outcome into st from public.markets where id=ob;
 log:=log||' clob_refund a='||bal_a||' b='||bal_b||' acct='||acct||' st='||st||' reserved_b='||(select reserved_balance from public.wallets where user_id=b);
 -- history view and loss summary still work
 perform set_config('request.jwt.claim.sub',a::text,true);
 log:=log||' hist_profit='||(select string_agg(round((x->>'profit')::numeric,4)::text,',') from jsonb_array_elements(private.market_history(mk)->'traders') x);
 log:=log||' loss='||(private.loss_summary()->>'loss');
 -- reopen requires future deadline; existing disputed market untouched
 set constraints all immediate;
 log:=log||' treasury_delta='||((select balance from private.credit_accounts where id='treasury')-treasury0);
 if log not like '% v2=pending st=proposed countdown=300 reopened=open/null/null/votes=0 traded_after_reopen dispute=disputed admin_settle=proposed/yes vote_blocked due_now=0 due_later=1 after_payout st=resolved%' or log not like '%refund_resolved a=1000.0% b=1000.0% c=1000.0% acct=0.0% double_blocked%' or log not like '%clob_refund a=1000.0% b=1000.0% acct=0.0 st=resolved/void reserved_b=0.0%' or log not like '%loss=0 treasury_delta=0.0%' then raise exception 'Unexpected result:%',log; end if;
 raise notice 'admin reopen/refund checks passed:%',log;
end $$;
rollback;
