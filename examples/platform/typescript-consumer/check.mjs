// Run against the generated platform client, never the hand-maintained template.
import assert from 'node:assert/strict';
import { pathToFileURL } from 'node:url';
const {createClient, waitFor} = await import(pathToFileURL(process.argv[2]).href);
if (!process.argv[3]) {
const calls = [];
let reply, token = 'first', tokenCalls = 0;
const client = createClient({baseUrl:'http://localhost:8787', token:()=>{tokenCalls++; return token;},
  fetch: async (url, init) => {calls.push({url, init}); if(reply instanceof Error) throw reply; return reply();}});
const pending = () => new Response(null, {status:202, headers:{Location:'/estimate?run_id=one', 'Retry-After':'0'}});
reply = pending;
const first = await client.estimate({submit:{units:3,price:4}, key:'one'});
assert.equal(first.kind, 'pending');
assert.equal(calls[0].init.headers.get('Idempotency-Key'), 'one');
assert.equal(calls[0].init.redirect, 'error');
token = 'refreshed';
reply = () => Response.json({amount:12});
const done = await waitFor((id,signal)=>client.estimate({resume:id,signal}), first);
assert.deepEqual(done, {kind:'completed',result:{amount:12}});
assert.equal(calls.at(-1).init.method, 'GET');
assert.equal(calls.at(-1).url.searchParams.get('run_id'), 'one');
assert.equal(calls.at(-1).init.headers.get('Authorization'), 'Bearer refreshed');
assert.equal(tokenCalls, 2);
for (const [status,body,kind] of [
 [409,{error:'RPC rejected'},'conflict'],
 [409,{code:'approval_declined',error:'Approval rejected'},'declined'],
 [503,{code:'run_failed',error:'exception'},'failed'],
 [503,{error:'Server busy'},'transport_error'],
 [422,{error:{code:'Invalid_order',details:'Invalid order'}},'rejected'],
]) {
 reply = ()=>Response.json(body,{status});
 assert.equal((await client.estimate({resume:'one'})).kind, kind);
}
reply = new TypeError('Disconnected');
const before = calls.length;
await assert.rejects(()=>client.estimate({submit:{units:3,price:4},key:'uncertain'}));
assert.equal(calls.length, before+1); // Never replay a possibly accepted submission.
let attempts = 0;
const retried = await waitFor(async ()=>{
 if(attempts++===0) return {kind:'transport_error',status:503,body:{}};
 return {kind:'completed',result:{amount:12}};
},first);
assert.equal(attempts,2); assert.equal(retried.kind,'completed');
let failedAttempts = 0;
await assert.rejects(()=>waitFor(async ()=>{failedAttempts++; throw new Error('offline');},first,{retries:1}),/offline/);
assert.equal(failedAttempts,2);
const controller = new AbortController();
const waiting = waitFor(async ()=>{throw new Error('must not poll');},{...first,retryAfter:30},{signal:controller.signal});
controller.abort();
await assert.rejects(()=>waiting);
await assert.rejects(()=>waitFor(async ()=>first,first,{maxPolls:1}),/polling limit/);
reply=()=>new Response(null,{status:202,headers:{Location:'http://other.example/estimate?run_id=one'}});
await assert.rejects(()=>client.estimate({resume:'one'}),/Location/);
reply=()=>new Response('not json',{status:200});
await assert.rejects(()=>client.estimate({resume:'one'}),/JSON response/);
console.log('Generated TypeScript: typed outcomes, token refresh, no submit replay, bounded polling and cancellation passed');
}

if (process.argv[3]) {
  const {execFileSync} = await import('node:child_process');
  const run = (...args) => JSON.parse(execFileSync(process.env.UF_BIN,args,{encoding:'utf8'}));
  const live = createClient({baseUrl:process.argv[3],token:()=>process.env.UF_TOKEN});
  assert.deepEqual(await live.quote({input:{units:3,price:4}}),{kind:'completed',result:{amount:12}});
  const pending = await live.estimate({submit:{units:3,price:4},key:'typescript-live'});
  assert.equal(pending.kind,'pending');
  assert.equal((await live.estimate({submit:{units:4,price:4},key:'typescript-live'})).kind,'conflict');
  run('worker','--once');
  assert.deepEqual(await live.estimate({resume:pending.runId}),{kind:'completed',result:{amount:12}});
  const invalid = await live.estimate({submit:{units:0,price:4},key:'typescript-invalid'});
  run('worker','--once');
  assert.deepEqual(await live.estimate({resume:invalid.runId}),
    {kind:'rejected',error:{code:'Invalid_order',details:'Invalid order'}});
  const review = await live.review({submit:{units:3,price:4},key:'typescript-review'});
  run('reject',review.runId);
  assert.equal((await live.review({resume:review.runId})).kind,'declined');
  console.log('Generated TypeScript against live HTTP: immediate, pending, resume, conflict, domain rejection and decline passed');
}
