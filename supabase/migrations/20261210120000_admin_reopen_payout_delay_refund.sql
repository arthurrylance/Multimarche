-- Admin recovery tools for market resolution.
--   1. Admins can reopen trading on any unresolved market (proposed, disputed or awaiting payout).
--      Votes are cleared and copied into the admin event, so the next proposal starts fresh.
--   2. A confirmed result (member votes or admin) waits 5 minutes before credits are paid.
--      During that window members can still dispute it and admins can reopen or refund.
--   3. Admins can refund a market at any time, including after payout. Every member's net
--      credit flow with the market (buys, sales, settlement) is reversed, so the market is
--      as if it never happened. Positions are zeroed; trade history is kept.
-- Existing users, markets, positions and history are not changed by this migration.

alter table public.markets add column if not exists payout_at timestamptz;
alter table public.markets add column if not exists refunded_at timestamptz;
grant select (payout_at, refunded_at) on public.markets to authenticated;

-- Pays a market at its stored outcome and marks it resolved.
create or replace function private.pay_market(p_market uuid) returns void language plpgsql security definer set search_path='' as $$
declare m public.markets;pay record;o text;
begin
 perform pg_advisory_xact_lock(84271001);
 select * into m from public.markets where id=p_market for update;
 if not found or m.status='resolved' or m.outcome is null then return;end if;
 o:=m.outcome;
 for pay in select user_id,sum(shares*case when o='void' then .5 when side=o then 1 else 0 end) amount from public.positions where market_id=p_market group by user_id order by user_id loop
  update public.wallets set balance=balance+pay.amount where user_id=pay.user_id;
  insert into public.ledger(user_id,market_id,amount,reason) values(pay.user_id,p_market,pay.amount,'Settlement: '||o);
 end loop;
 update public.markets set status='resolved',resolved_at=now(),resolution_disputed=false,probability=case o when 'yes' then 1 when 'no' then 0 else .5 end where id=p_market;
end $$;

-- Pays every market whose 5-minute countdown has finished. Run by pg_cron and on client sync.
create or replace function private.finalize_due_payouts() returns integer language plpgsql security definer set search_path='' as $$
declare r record;n integer:=0;
begin
 if not exists(select 1 from public.markets where status='proposed' and payout_at<=clock_timestamp()) then return 0;end if;
 perform pg_advisory_xact_lock(84271001);
 for r in select id from public.markets where status='proposed' and payout_at<=clock_timestamp() and outcome is not null and not coalesce(resolution_disputed,false) order by payout_at,id loop
  perform private.pay_market(r.id);n:=n+1;
 end loop;
 return n;
end $$;

-- Reverses every member's net credit flow with a market and closes it as refunded.
create or replace function private.refund_market(p_market uuid) returns jsonb language plpgsql security definer set search_path='' as $$
declare m public.markets;r record;o record;total numeric;available numeric;funding numeric:=0;remaining numeric;members integer:=0;paid numeric:=0;reclaimed numeric:=0;
begin
 perform pg_advisory_xact_lock(84271001);
 select * into m from public.markets where id=p_market for update;
 if not found then raise exception 'Unknown market';end if;
 if m.refunded_at is not null then raise exception 'This market was already refunded';end if;
 for o in select id from public.orders where market_id=p_market and status='open' order by sequence loop
  perform private.close_order(o.id,'cancelled','Market refunded by admin');
 end loop;
 select coalesce(-sum(amount),0) into total from public.ledger where market_id=p_market;
 select balance into available from private.credit_accounts where id='market:'||p_market;
 if total>available then funding:=total-available;perform private.transfer('treasury','market:'||p_market,funding,'Refund funding',p_market);end if;
 -- Reclaim first (members who took credits out), then repay members who put credits in.
 for r in select user_id,-sum(amount) refund from public.ledger where market_id=p_market group by user_id having sum(amount)<>0 order by -sum(amount)>0,user_id loop
  if r.refund<0 then
   if exists(select 1 from public.wallets w where w.user_id=r.user_id and w.balance+r.refund<w.reserved_balance) then
    for o in select id,market_id from public.orders where user_id=r.user_id and status='open' and action='buy' order by sequence loop
     perform private.close_order(o.id,'cancelled','Credits reclaimed by a market refund');perform private.refresh_book(o.market_id);
    end loop;
   end if;
   reclaimed:=reclaimed-r.refund;
  else paid:=paid+r.refund;end if;
  update public.wallets set balance=balance+r.refund where user_id=r.user_id;
  insert into public.ledger(user_id,market_id,amount,reason) values(r.user_id,p_market,r.refund,'Admin refund');
  members:=members+1;
 end loop;
 update public.positions set shares=0,reserved_shares=0,net_cost=0 where market_id=p_market and (shares<>0 or reserved_shares<>0 or net_cost<>0);
 if m.execution_model='clob' then update public.markets set q_yes=0,q_no=0 where id=p_market;end if;
 if m.status<>'resolved' then
  -- The status trigger returns any unused AMM reserve to treasury and settles leverage loans.
  update public.markets set status='resolved',outcome='void',resolved_at=now(),admin_resolved=true,resolution_disputed=false,payout_at=null,refunded_at=clock_timestamp(),probability=.5 where id=p_market;
 else
  update public.markets set refunded_at=clock_timestamp() where id=p_market;
  select balance into remaining from private.credit_accounts where id='market:'||p_market;
  if remaining>0 then perform private.transfer('market:'||p_market,'treasury',remaining,'Unused reserve',p_market);end if;
 end if;
 return jsonb_build_object('members',members,'paid',paid,'reclaimed',reclaimed,'treasury_funding',funding);
end $$;

revoke all on function private.pay_market(uuid) from public, anon, authenticated;
revoke all on function private.finalize_due_payouts() from public, anon, authenticated;
revoke all on function private.refund_market(uuid) from public, anon, authenticated;

-- Member votes: a confirmed result starts the payout countdown instead of paying at once.
create or replace function private.reconcile_resolution(p_market uuid) returns text language plpgsql security definer set search_path='' as $$
declare m public.markets;kinds integer;confirmations integer;winner text;
begin
 perform private.require_member();perform pg_advisory_xact_lock(84271001);
 select * into m from public.markets where id=p_market for update;
 if not found or m.status='resolved' then raise exception 'No unresolved market';end if;
 if m.admin_resolved and m.payout_at is not null then return 'pending';end if;
 select count(distinct outcome),count(*),min(outcome) into kinds,confirmations,winner from public.resolution_votes where market_id=p_market;
 if kinds=0 then
  update public.markets set status='open',outcome=null,resolution_disputed=false,payout_at=null,state_changed_at=clock_timestamp() where id=p_market;return 'open';
 elsif kinds>1 then
  update public.markets set status='proposed',outcome=null,resolution_disputed=true,payout_at=null,state_changed_at=clock_timestamp() where id=p_market;return 'disputed';
 elsif confirmations<m.required_verifications or m.volume>2000 then
  update public.markets set status='proposed',outcome=winner,resolution_disputed=false,payout_at=null,state_changed_at=clock_timestamp() where id=p_market;return 'proposed';
 end if;
 update public.markets set status='proposed',outcome=winner,resolution_disputed=false,
  payout_at=case when m.payout_at is not null and m.outcome=winner then m.payout_at else clock_timestamp()+interval '5 minutes' end
 where id=p_market;
 return 'pending';
end $$;

create or replace function private.resolve_market(p_market uuid, p_outcome text, p_evidence text) returns text language plpgsql security definer set search_path='' as $$
declare uid uuid:=private.require_player();m public.markets;previous text;
begin
 perform pg_advisory_xact_lock(84271001);
 if p_outcome is null or p_outcome not in ('yes','no','void') then raise exception 'Invalid outcome';end if;
 select * into m from public.markets where id=p_market for update;
 if not found or m.history_deleted_at is not null then raise exception 'Market not found';end if;
 if m.status='resolved' then raise exception 'Already resolved';end if;
 if m.admin_resolved and m.payout_at is not null then raise exception 'An admin set this result. Ask an admin to reopen it if it is wrong.';end if;
 select outcome into previous from public.resolution_votes where market_id=p_market and user_id=uid;
 if previous=p_outcome then raise exception 'You already voted %; change your vote or withdraw it',upper(p_outcome);end if;
 insert into public.resolution_votes(market_id,user_id,outcome,evidence) values(p_market,uid,p_outcome,coalesce(trim(p_evidence),'')) on conflict(market_id,user_id) do update set outcome=excluded.outcome,evidence=excluded.evidence,created_at=clock_timestamp();
 return private.reconcile_resolution(p_market);
end $$;

create or replace function private.withdraw_resolution(p_market uuid) returns void language plpgsql security definer set search_path='' as $$
declare uid uuid:=private.require_player();
begin
 perform pg_advisory_xact_lock(84271001);
 if not exists(select 1 from public.markets where id=p_market and status='proposed') then raise exception 'No pending proposal';end if;
 if exists(select 1 from public.markets where id=p_market and admin_resolved and payout_at is not null) then raise exception 'An admin set this result. Ask an admin to reopen it if it is wrong.';end if;
 delete from public.resolution_votes where market_id=p_market and user_id=uid;
 if not found then raise exception 'You have no vote to withdraw';end if;
 perform private.reconcile_resolution(p_market);
end $$;

-- Admin market actions: settle now starts the countdown; adds reopen and refund.
create or replace function private.admin_market(p_market uuid, p_action text, p_data jsonb, p_reason text) returns void language plpgsql security definer set search_path='' as $$
declare uid uuid:=private.require_admin();m public.markets;o text;yr text;nr text;new_close timestamptz;extra jsonb:='{}';
begin
 perform pg_advisory_xact_lock(84271001);
 p_reason:=coalesce(nullif(trim(p_reason),''),'Admin '||p_action);
 select * into m from public.markets where id=p_market for update;
 if not found then raise exception 'Unknown market';end if;
 if p_action='pause' and m.status<>'resolved' then update public.markets set paused=true where id=p_market;
 elsif p_action='resume' and m.status<>'resolved' then update public.markets set paused=false where id=p_market;
 elsif p_action='edit' and m.status<>'resolved' then
  yr:=coalesce(p_data->>'yes_rule',p_data->>'description',m.yes_rule);nr:=coalesce(p_data->>'no_rule',m.no_rule);
  if nullif(trim(coalesce(p_data->>'title',m.title)),'') is null or nullif(trim(yr),'') is null or nullif(trim(nr),'') is null then raise exception 'Question and Yes/No meanings are required';end if;
  update public.markets set title=coalesce(p_data->>'title',title),yes_rule=yr,no_rule=nr,description='Yes: '||yr||E'\nNo: '||nr,closes_at=coalesce((p_data->>'closes_at')::timestamptz,closes_at) where id=p_market;
 elsif p_action='settle' and m.status<>'resolved' then
  o:=p_data->>'outcome';if o is null or o not in ('yes','no','void') then raise exception 'Invalid outcome';end if;
  update public.markets set status='proposed',outcome=o,admin_resolved=true,resolution_disputed=false,payout_at=clock_timestamp()+interval '5 minutes' where id=p_market;
  if coalesce((p_data->>'immediate')::boolean,false) then perform private.pay_market(p_market);end if;
  extra:=jsonb_build_object('payout_at',(select payout_at from public.markets where id=p_market));
 elsif p_action='reopen' and m.status<>'resolved' then
  new_close:=coalesce((p_data->>'closes_at')::timestamptz,m.closes_at);
  if new_close<=clock_timestamp() then raise exception 'Choose a new deadline in the future to reopen trading';end if;
  select jsonb_build_object('cleared_votes',coalesce(jsonb_agg(to_jsonb(v) order by v.created_at,v.user_id),'[]'::jsonb)) into extra from public.resolution_votes v where v.market_id=p_market;
  delete from public.resolution_votes where market_id=p_market;
  update public.markets set status='open',outcome=null,resolution_disputed=false,admin_resolved=false,payout_at=null,paused=false,closes_at=new_close where id=p_market;
 elsif p_action='refund' then
  if m.economy_round is distinct from (select reset_version from private.economy where id=1) then raise exception 'This market is from before the last economy reset and cannot be refunded';end if;
  extra:=private.refund_market(p_market);
 elsif p_action='archive' and m.status='resolved' then update public.markets set archived=true where id=p_market;
 else raise exception 'Action not allowed for this market state';end if;
 insert into public.admin_events(actor_id,action,target_id,reason,details) values(uid,'market_'||p_action,p_market::text,p_reason,jsonb_build_object('before',to_jsonb(m),'change',p_data)||extra);
end $$;

-- Economy reset must still settle open markets at once (balances are reclaimed right after).
do $$
declare d text:=pg_get_functiondef('private.admin_reset_economy'::regproc);
begin
 if position('{"outcome":"void"}' in d)=0 then raise exception 'admin_reset_economy changed; update it by hand';end if;
 execute replace(d,'{"outcome":"void"}','{"outcome":"void","immediate":true}');
end $$;

create or replace function private.sync_orders() returns void language plpgsql security definer set search_path='' as $$
begin perform private.require_member();perform private.finalize_due_payouts();perform private.expire_orders(null);perform private.settle_finished_loans(null,null);end $$;

-- A refunded market leaves everyone where they started.
create or replace function private.market_history(p_market uuid) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare m public.markets;traders jsonb;votes jsonb;override jsonb;
begin
 perform private.require_member();select * into m from public.markets where id=p_market;
 if not found or (m.history_deleted_at is not null and not private.is_admin()) or m.status<>'resolved' then raise exception 'Choose a resolved market';end if;
 with trading as (
  select user_id,coalesce(sum(total) filter(where action='buy'),0) spent,coalesce(sum(total) filter(where action='sell'),0) received from public.trades where market_id=p_market group by user_id
 ), holdings as (
  select user_id,coalesce(sum(shares) filter(where side='yes'),0) yes_shares,coalesce(sum(shares) filter(where side='no'),0) no_shares from public.positions where market_id=p_market group by user_id
 ), results as (
  select coalesce(t.user_id,h.user_id) user_id,coalesce(t.spent,0) spent,coalesce(t.received,0) received,coalesce(h.yes_shares,0) yes_shares,coalesce(h.no_shares,0) no_shares,
   case when m.refunded_at is not null then coalesce(t.spent,0)-coalesce(t.received,0)
    when m.outcome='yes' then coalesce(h.yes_shares,0) when m.outcome='no' then coalesce(h.no_shares,0) else (coalesce(h.yes_shares,0)+coalesce(h.no_shares,0))*.5 end payout
  from trading t full join holdings h on h.user_id=t.user_id
 ) select coalesce(jsonb_agg(to_jsonb(r)||jsonb_build_object('profit',r.received+r.payout-r.spent) order by r.user_id),'[]'::jsonb) into traders from results r;
 select coalesce(jsonb_agg(to_jsonb(v) order by v.created_at,v.user_id),'[]'::jsonb) into votes from public.resolution_votes v where market_id=p_market;
 if m.admin_resolved then select jsonb_build_object('user_id',actor_id,'reason',reason,'created_at',created_at) into override from public.admin_events where target_id=p_market::text and action in ('market_settle','market_refund') order by created_at desc limit 1;end if;
 return jsonb_build_object('traders',traders,'votes',votes,'admin_resolution',override,'refunded_at',m.refunded_at);
end $$;

create or replace function private.loss_summary() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare uid uuid:=private.require_member();h record;t record;m public.markets;quantity numeric;basis numeric;released numeric;cash numeric;open_basis numeric:=0;net numeric:=0;payout numeric;baseline numeric;loss numeric;latest timestamptz;cutoff timestamptz:=now()-interval '24 hours';round_id bigint;
begin
 select reset_version into round_id from private.economy where id=1;
 select balance-loan_collateral into cash from public.wallets where user_id=uid;
 for h in select distinct trade_record.market_id,trade_record.side from public.trades trade_record join public.markets current_market on current_market.id=trade_record.market_id where trade_record.user_id=uid and current_market.economy_round=round_id and current_market.refunded_at is null loop
  quantity:=0;basis:=0;
  for t in select * from public.trades where user_id=uid and market_id=h.market_id and side=h.side order by created_at,sequence loop
   if t.action='buy' then quantity:=quantity+t.shares;basis:=basis+t.total;
   else
    released:=case when quantity>0 then basis*least(t.shares,quantity)/quantity else 0 end;
    quantity:=greatest(0,quantity-t.shares);basis:=greatest(0,basis-released);
    if t.created_at>=cutoff then net:=net+t.total-released;latest:=greatest(latest,t.created_at);end if;
   end if;
  end loop;
  select * into m from public.markets where id=h.market_id;
  if m.status='resolved' then
   payout:=quantity*case when m.outcome='void' then .5 when m.outcome=h.side then 1 else 0 end;
   if m.resolved_at>=cutoff then net:=net+payout-basis;latest:=greatest(latest,m.resolved_at);end if;
  else open_basis:=open_basis+basis;end if;
 end loop;
 baseline:=greatest(0,round(cash+open_basis-net,2));loss:=greatest(0,round(-net,2));
 return jsonb_build_object('window_hours',24,'loss',loss,'baseline',baseline,'ratio',case when baseline>0 then loss/baseline else 0 end,'triggered',baseline>0 and loss>=baseline*.5,'key',round_id::text||':'||coalesce(latest::text,'none')||':'||loss::text);
end $$;

-- Pay finished countdowns even when nobody has the app open.
select cron.schedule('market-payouts','15 seconds','select private.finalize_due_payouts();');
