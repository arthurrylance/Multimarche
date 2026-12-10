import {useCallback,useEffect,useRef,useState} from 'react';
import type {FormEvent} from 'react';
import {Users,ShieldCheck,Timer,RotateCcw,Undo2} from 'lucide-react';
import {supabase} from './db';
import Modal from './Modal';
import {DateTimeInput} from './DateInput';
import {schoolDateTime} from './ending-times.mjs';
import type {Market,Vote} from './types';
export const countdown=(ms:number)=>{const s=Math.max(0,Math.ceil(ms/1000));return `${Math.floor(s/60)}:${String(s%60).padStart(2,'0')}`;};
type Dialog='vote'|'admin'|'reopen'|'refund'|null;
export default function ResolutionPanel({market:m,votes,userId,admin,frozen,name,refresh,notify}:{market:Market;votes:Vote[];userId:string;admin:boolean;frozen:boolean;name:(id:string)=>string;refresh:()=>void;notify:(s:string)=>void}){
 const[dialog,setDialog]=useState<Dialog>(null),[outcome,setOutcome]=useState('yes'),[evidence,setEvidence]=useState(''),[closes,setCloses]=useState(''),[busy,setBusy]=useState(false),[error,setError]=useState(''),[now,setNow]=useState(Date.now());
 const flight=useRef(false),close=useCallback(()=>setDialog(null),[]),mine=votes.find(v=>v.user_id===userId);
 const payoutAt=m.status==='proposed'&&m.payout_at?Date.parse(m.payout_at):null,left=payoutAt===null?0:payoutAt-now,pending=payoutAt!==null;
 // Tick once a second while a payout is counting down, then refresh so the app picks up the settlement.
 useEffect(()=>{if(payoutAt===null)return;const id=window.setInterval(()=>setNow(Date.now()),1000);return()=>window.clearInterval(id);},[payoutAt]);
 const refreshed=useRef<number|null>(null);
 const due=payoutAt!==null&&left<=0;
 useEffect(()=>{if(!due||refreshed.current===payoutAt)return;refreshed.current=payoutAt;const id=window.setTimeout(refresh,2000);return()=>window.clearTimeout(id);},[due,payoutAt,refresh]);
 const counts={yes:votes.filter(v=>v.outcome==='yes').length,no:votes.filter(v=>v.outcome==='no').length,void:votes.filter(v=>v.outcome==='void').length};
 const disputed=m.resolution_disputed||Object.values(counts).filter(n=>n>0).length>1;
 const requiredVotes=m.required_verifications??2;
 const adminRequired=m.volume>2000;
 const adminLocked=pending&&m.admin_resolved;
 const awaitingAdmin=!pending&&adminRequired&&!disputed&&m.status==='proposed'&&m.outcome!==null&&counts[m.outcome]>=requiredVotes;
 const deadlinePassed=Date.parse(m.closes_at)<=now;
 const open=(next:string,kind:Dialog='vote')=>{setOutcome(next);setEvidence('');setCloses('');setError('');setDialog(kind);};
 const submit=async(e:FormEvent)=>{
  e.preventDefault();if(flight.current||frozen)return;flight.current=true;setBusy(true);setError('');
  try{
   const kind=dialog;
   const{data,error}=kind==='admin'?await supabase.rpc('admin_market',{p_market:m.id,p_action:'settle',p_data:{outcome},p_reason:evidence||`Admin confirmed ${outcome}`})
    :kind==='reopen'?await supabase.rpc('admin_market',{p_market:m.id,p_action:'reopen',p_data:closes?{closes_at:schoolDateTime(closes).toISOString()}:{},p_reason:evidence||'Admin reopened trading'})
    :kind==='refund'?await supabase.rpc('admin_market',{p_market:m.id,p_action:'refund',p_data:{},p_reason:evidence||'Admin refunded the market'})
    :await supabase.rpc('resolve_market',{p_market:m.id,p_outcome:outcome,p_evidence:evidence});
   if(error)throw error;setDialog(null);refresh();
   notify(kind==='admin'?`Result set to ${outcome.toUpperCase()}. Credits pay out in 5 minutes.`:kind==='reopen'?'Trading reopened. Votes were cleared.':kind==='refund'?'Everyone’s credits for this market were refunded.':data==='pending'?'Result confirmed. Credits pay out in 5 minutes.':data==='disputed'?'Disagreement recorded. Result is disputed.':'Your vote was recorded.');
  }catch(e){setError((e as {message?:string}).message||'Could not complete this action.');}finally{flight.current=false;setBusy(false);}
 };
 const withdraw=async()=>{
  if(flight.current||frozen)return;flight.current=true;setBusy(true);setError('');
  try{const{error}=await supabase.rpc('withdraw_resolution',{p_market:m.id});if(error)throw error;refresh();notify('Your vote was withdrawn.');}catch(e){setError((e as {message?:string}).message||'Could not withdraw vote.');}finally{flight.current=false;setBusy(false);}
 };
 const refundButton=admin&&!m.refunded_at&&<button className="text-button delete-user" disabled={busy||frozen} onClick={()=>open('yes','refund')}><Undo2 size={14}/>Refund everyone</button>;
 const dialogs=dialog&&<Modal title={dialog==='admin'?'Resolve as admin':dialog==='reopen'?'Reopen trading':dialog==='refund'?'Refund everyone':mine?'Change your vote':'Vote on result'} onClose={close}><form onSubmit={submit}>
  <p className="modal-intro">{dialog==='admin'?'Sets the result now. Credits pay out after a 5-minute countdown, during which you can still reopen or refund. This override is recorded.'
   :dialog==='reopen'?'Clears every vote and the proposed result, and opens trading again. Positions and open balances are kept. The cleared votes are kept in the admin log.'
   :dialog==='refund'?`Every member gets back exactly what they put into this market, minus what they took out (sales${m.status==='resolved'?' and the settlement payout':''}). Positions are closed and the market is marked refunded. Members who made a profit here will have it taken back, even if their balance goes below zero. This cannot be undone.`
   :`${requiredVotes} accounts must agree. Once they do, credits pay out after 5 minutes. Opposing votes pause settlement until the disagreement is cleared. Proposing a result stops trading.`}</p>
  {(dialog==='vote'||dialog==='admin')&&<label>Outcome<select value={outcome} onChange={e=>setOutcome(e.target.value)}><option value="yes">Yes — it happened</option><option value="no">No — it didn’t</option><option value="void">Void — unclear</option></select></label>}
  {dialog==='reopen'&&<div className="date-time-field"><span>{deadlinePassed?'New deadline (required, the old one has passed)':'New deadline (optional)'}</span><DateTimeInput label="New deadline" value={closes} onChange={setCloses}/><small>Europe/Zurich</small></div>}
  {dialog==='refund'&&<label className="checkbox-label"><input type="checkbox" required/>Refund every member’s credits for this market.</label>}
  <label>Note (optional)<textarea rows={3} placeholder={dialog==='vote'?'What did you observe?':'Reason, for the admin log'} value={evidence} onChange={e=>setEvidence(e.target.value)}/></label>
  {error&&<p className="form-error" role="alert">{error}</p>}
  <button className="primary full" disabled={busy||frozen||(dialog==='reopen'&&deadlinePassed&&!closes)}>{busy?'Submitting…':dialog==='admin'?'Set result':dialog==='reopen'?'Reopen trading':dialog==='refund'?'Refund everyone':'Submit my vote'}<ShieldCheck size={17}/></button>
 </form></Modal>;
 if(m.status==='resolved')return admin&&!m.refunded_at?<><div className="resolution-actions admin-refund-row">{refundButton}</div>{error&&!dialog&&<p className="form-error" role="alert">{error}</p>}{dialogs}</>:null;
 return <><section className="resolution-box"><div className="resolution-icon">{pending?<Timer size={22}/>:<Users size={22}/>}</div><div>
  <h3>{pending?(left>0?`Paying out in ${countdown(left)}`:'Paying out now…'):disputed?'Result disputed':awaitingAdmin?'Awaiting admin confirmation':m.status==='proposed'?'Confirm or disagree':'Resolve market'}</h3>
  <p>{pending?`${m.outcome?.toUpperCase()} ${m.admin_resolved?'was set by an admin':'was confirmed'}. Credits are paid when the countdown ends.${m.admin_resolved?' If this is wrong, an admin can reopen or refund before then.':' You can still disagree before then.'}`:disputed?'Trading and payouts stay paused while votes disagree. Change or withdraw your vote, or ask an admin to resolve or reopen trading.':m.status==='proposed'?`${m.outcome?.toUpperCase()} proposed. ${counts[m.outcome as keyof typeof counts]??0}/${requiredVotes} agree. You can choose a different result.`:`${requiredVotes} different accounts must agree, with no opposing votes.`}</p>
  {adminRequired&&!pending&&<p>Markets with more than 2,000 credits in trading volume require admin confirmation before payouts.</p>}
  {votes.length>0&&<div className="resolution-counts"><span className="positive">Yes {counts.yes}</span><span className="negative">No {counts.no}</span><span>Void {counts.void}</span></div>}
  {votes.map(v=><blockquote key={v.user_id}><b>{name(v.user_id)} · {v.outcome.toUpperCase()}</b>{v.evidence&&<p>{v.evidence}</p>}</blockquote>)}
  <div className="resolution-actions">{!adminLocked&&(mine?<><button className="secondary" disabled={busy||frozen} onClick={()=>open(mine.outcome)}>Change my vote</button><button className="text-button" disabled={busy||frozen} onClick={()=>void withdraw()}>Withdraw my vote</button></>:<><button className="secondary yes-button" disabled={busy||frozen} onClick={()=>open('yes')}>Yes, it happened</button><button className="secondary no-button" disabled={busy||frozen} onClick={()=>open('no')}>No, it didn’t</button><button className="secondary" disabled={busy||frozen} onClick={()=>open('void')}>Void / unclear</button></>)}
  {admin&&<button className="secondary admin-resolve-button" disabled={busy||frozen} onClick={()=>open(m.outcome??'yes','admin')}>{pending?'Change result as admin':awaitingAdmin?'Confirm result as admin':'Resolve as admin'}</button>}
  {admin&&m.status==='proposed'&&<button className="secondary" disabled={busy||frozen} onClick={()=>open('yes','reopen')}><RotateCcw size={14}/>Reopen trading</button>}
  {refundButton}</div>
  {error&&!dialog&&<p className="form-error" role="alert">{error}</p>}
 </div></section>{dialogs}</>;
}
