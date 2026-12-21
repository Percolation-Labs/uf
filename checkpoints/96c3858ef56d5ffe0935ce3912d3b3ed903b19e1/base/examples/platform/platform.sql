-- Apply as schema owner after api, uf.grants and authenticator exist.
do $$begin if not exists(select 1 from pg_roles where rolname='uf_service') then
 create role uf_service nologin;end if;end $$;
grant uf_service to authenticator;
grant usage on schema api to uf_service;
-- Ordered lanes are a durable-job primitive, independent of event delivery.
create table if not exists uf.lanes(id text primary key, completed bigint not null default 0);
create table if not exists uf.runs(
 id uuid primary key default gen_random_uuid(),
 principal text not null, operation text not null, request_key text not null,
 unique(principal,operation,request_key),
 graph boolean not null default false, build text not null, required jsonb not null, expires timestamptz not null,
 args jsonb not null, checkpoint jsonb not null, scheduled bigint,
 due timestamptz not null, state text not null check(state in
 ('waiting','queued','running','succeeded','failed','rejected')),
 step int not null default 0, attempts int not null default 0,
 retries int not null check(retries between 0 and 10),
 context jsonb not null default '{}',
 lane text references uf.lanes, ordinal bigint,
 lease uuid, lease_until timestamptz, result jsonb, domain_error jsonb, failure text
);
alter table uf.runs add column if not exists domain_error jsonb;
alter table uf.runs add column if not exists context jsonb not null default '{}';
alter table uf.runs add column if not exists lane text references uf.lanes;
alter table uf.runs add column if not exists ordinal bigint;
alter table uf.runs add column if not exists queue text not null default 'default'
 check(queue ~ '^[a-z0-9_.-]{1,64}$');
create index if not exists uf_queue_runs on uf.runs(build,queue,due) where state in ('queued','running','waiting');
create unique index if not exists uf_lane_order on uf.runs(lane,ordinal);
create index if not exists uf_ready on uf.runs(build,due) where state in ('queued','running');
create table if not exists uf.events(
 event_id bigint generated always as identity primary key, run_id uuid references uf.runs,
 recorded_at timestamptz not null default clock_timestamp(), state text not null,
 step int not null, attempt int not null, failure text
);
-- A graph planner holds the run lease. Tasks have independent leases.
create table if not exists uf.tasks(
 run_id uuid references uf.runs, node text, primary key(run_id,node),
 op text not null, input jsonb not null, deps text[] not null,
 bucket text not null, width int not null check(width between 1 and 32),
 state text not null default 'queued' check(state in ('queued','running','succeeded','failed','cancelled')),
 attempts int not null default 0, retries int not null check(retries between 0 and 10),
 due timestamptz not null default clock_timestamp(), lease uuid, lease_until timestamptz,
 result jsonb, failure text
);
alter table uf.tasks add column if not exists queue text not null default 'default'
 check(queue ~ '^[a-z0-9_.-]{1,64}$');
alter table uf.tasks add column if not exists traceparent text;
alter table uf.tasks add column if not exists completion_traceparent text;
create index if not exists uf_queue_tasks on uf.tasks(queue,run_id,due) where state in ('queued','running');
create index if not exists uf_tasks_ready on uf.tasks(run_id,due) where state in ('queued','running');
alter table uf.events add column if not exists node text;
create or replace function uf.task_event() returns trigger language plpgsql set search_path=pg_catalog as $$
begin
 insert into uf.events(run_id,node,state,step,attempt,failure)
 values(new.run_id,new.node,new.state,0,new.attempts,new.failure);
 return new;
end $$;
create or replace trigger task_transition after insert or update on uf.tasks
 for each row execute function uf.task_event();

create or replace function uf.graph_status(ref uuid) returns jsonb language sql stable set search_path=pg_catalog as $$
 select jsonb_build_object(
 'tasks',coalesce((select jsonb_agg(jsonb_build_object('node',node,'operation',op,'depends_on',deps,
 'state',state,'attempts',attempts,'error',failure,'queue',queue) order by node) from uf.tasks where run_id=ref),'[]'),
 'history',coalesce((select jsonb_agg(jsonb_build_object('node',node,'state',state,'at',recorded_at,
 'attempt',attempt,'error',failure) order by event_id) from uf.events where run_id=ref),'[]'))
$$;
create index if not exists uf_history on uf.events(run_id,event_id);

create or replace function uf.log_event() returns trigger language plpgsql set search_path=pg_catalog as $$
begin
 insert into uf.events(run_id,state,step,attempt,failure)
 values(new.id,new.state,new.step,new.attempts,new.failure);
 if new.graph and new.state in ('failed','rejected') then
   update uf.tasks set state='cancelled',lease=null,lease_until=null
     where run_id=new.id and state in ('queued','running');
 end if;
 return new;
end $$;
create or replace trigger transitions after insert or update on uf.runs
 for each row execute function uf.log_event();

create or replace function api.uf_access(who text) returns jsonb language sql stable security definer
set search_path=pg_catalog as $$
 select coalesce(jsonb_object_agg(fn,scope),'{}') from uf.grants where subject=who
$$;
create or replace function uf.allowed(job uf.runs) returns boolean language sql volatile
set search_path=pg_catalog as $$
 select job.expires > clock_timestamp() and api.uf_access(job.principal) @> job.required
$$;
create or replace function uf.receipt(job uf.runs) returns jsonb language sql stable
set search_path=pg_catalog as $$
 select jsonb_build_object('operation',job.operation,'run_id',job.id,'state',job.state)
$$;

-- Persist only bounded W3C v00 context, never arbitrary request headers.
create or replace function uf.trace_parent(value text) returns text
language sql immutable set search_path=pg_catalog as $$
 select case when value ~ '^00-[0-9a-f]{32}-[0-9a-f]{16}-[0-9a-f]{2}$'
   and substr(value,4,32)<>repeat('0',32) and substr(value,37,16)<>repeat('0',16)
 then value else null end
$$;

create or replace function uf.enqueue(data jsonb) returns jsonb language plpgsql
set search_path=pg_catalog as $$
declare r uf.runs; at_time bigint:=(data->>'at')::bigint;
begin
 if at_time is not null and at_time >= (data->>'expires')::bigint then raise sqlstate 'PT422';end if;
 insert into uf.runs(principal,operation,request_key,build,required,expires,args,checkpoint,scheduled,due,state,retries,graph,lane,ordinal,context,queue)
 values(data->>'subject',data->>'operation',data->>'key',data->>'build',data->'required',
 to_timestamp((data->>'expires')::bigint),data->'args',data->'args',at_time,
 coalesce(to_timestamp(at_time),clock_timestamp()),
 case when (data->>'approval')::boolean then 'waiting' else 'queued' end,(data->>'retry')::int,coalesce((data->>'graph')::boolean,false),
 data->>'lane',(data->>'ordinal')::bigint,coalesce(data->'context','{}'::jsonb)||jsonb_strip_nulls(jsonb_build_object('traceparent',uf.trace_parent(data->>'traceparent'))),coalesce(data->>'queue','default'))
 on conflict(principal,operation,request_key) do nothing returning * into r;
 if not found then
   select * into strict r from uf.runs where principal=data->>'subject'
    and operation=data->>'operation' and request_key=data->>'key';
   if r.args is distinct from (data->'args') or r.scheduled is distinct from at_time
    or r.build<>data->>'build' or r.queue<>coalesce(data->>'queue','default') then raise sqlstate 'PT409'; end if;
 end if;
 return uf.receipt(r);
end $$;

create or replace function api.uf_submit(data jsonb) returns jsonb language plpgsql security definer
set search_path=pg_catalog as $$
begin
 if not (api.uf_access(data->>'subject') @> (data->'required'))
 or (data->>'expires')::bigint <= extract(epoch from clock_timestamp())
 then raise insufficient_privilege;end if;
 if data ?| array['lane','ordinal','context'] then raise sqlstate 'PT422';end if;
 return uf.enqueue(data);
end $$;

create or replace function api.uf_status(who text,ref uuid) returns jsonb language sql stable security definer
set search_path=pg_catalog as $$
 select uf.receipt(r)||jsonb_build_object('operation',operation,'step',step,
 'result',result,'domain_error',domain_error,'error',failure,'required',required)||case when r.graph then uf.graph_status(r.id) else '{}'::jsonb end from uf.runs r where id=ref and principal=who
$$;

create or replace function api.uf_decide(ref uuid,approve boolean) returns jsonb language plpgsql security definer
set search_path=pg_catalog as $$
declare r uf.runs;
begin
 update uf.runs set state=case when approve then 'queued' else 'rejected' end
 where id=ref and state='waiting' returning * into r;
 if not found then raise sqlstate 'PT409';end if;
 return uf.receipt(r);
end $$;

-- All writers lock the parent first. Only materialize a task once its inputs exist.
-- Shared eligibility for claims and metrics. Rank only due tasks; map width is
-- shared across workers and queues. Metrics are a snapshot, not a reservation.
create or replace view uf.dispatch as
with pending as (
 select t.*, row_number() over(partition by run_id,queue,bucket,
   case when bucket='' then node else '' end order by due,node) as rank
 from uf.tasks t where state='queued' and due<=clock_timestamp()
), candidates as (
 select r.id as run_id,null::text as node,r.build,r.queue,r.due,
   (not uf.allowed(r) or r.attempts>r.retries) as cleanup
 from uf.runs r where
 (r.lane is null or r.ordinal=(select completed+1 from uf.lanes where id=r.lane)) and
 ((r.state='queued' and r.due<=clock_timestamp()) or
  (r.state='running' and r.lease_until<=clock_timestamp()) or
  (r.state='waiting' and r.expires<=clock_timestamp()))
 union all
 select r.id,t.node,r.build,t.queue,t.due,
   (not uf.allowed(r) or r.attempts>r.retries or t.attempts>t.retries)
 from uf.runs r join uf.tasks t on t.run_id=r.id
 left join pending p on p.run_id=t.run_id and p.node=t.node
 where r.graph and r.state='running' and r.lease is null and
 (r.lane is null or r.ordinal=(select completed+1 from uf.lanes where id=r.lane)) and
 ((t.state='running' and t.lease_until<=clock_timestamp()) or
  (p.node is not null and (t.bucket='' or p.rank<=t.width-(
    select count(*) from uf.tasks busy where busy.run_id=t.run_id and busy.bucket=t.bucket and busy.state='running'))))
)
select * from candidates;

create or replace function uf.ready(ref uuid,queue_name text) returns text
language sql volatile set search_path=pg_catalog as $$
 select node from uf.dispatch where run_id=ref and queue=queue_name and node is not null
 order by due,node limit 1
$$;
create or replace function uf.ready(ref uuid) returns text
language sql volatile set search_path=pg_catalog as $$ select uf.ready(ref,'default') $$;

create or replace function uf.end_task(r uf.runs,t uf.tasks,outcome text,val jsonb,completion_parent text)
returns jsonb language plpgsql set search_path=pg_catalog as $$
begin
 if outcome='busy' then
   t.state:='queued';t.attempts:=t.attempts-1;t.due:=clock_timestamp()+interval '0.5 seconds';
 elsif outcome='done' and octet_length(val::text)<=8192 then t.state:='succeeded';t.result:=val;
 elsif outcome='exception' and t.attempts<=t.retries then
   t.state:='queued';t.due:=clock_timestamp()+interval '1 second'*t.attempts;
 else t.state:='failed';t.failure:=case when outcome='done' then 'output_limit' else outcome end;
 end if;
 update uf.tasks set state=t.state,attempts=t.attempts,due=t.due,result=t.result,failure=t.failure,completion_traceparent=uf.trace_parent(completion_parent),
 lease=null,lease_until=null where run_id=r.id and node=t.node;
 if t.state<>'queued' then
   update uf.runs set step=step+1,state=case when lease is null then 'queued' else state end
   where id=r.id returning * into r;
 end if;
 return uf.receipt(r);
end $$;

create or replace function uf.end_task(r uf.runs,t uf.tasks,outcome text,val jsonb) returns jsonb
language sql volatile set search_path=pg_catalog as $$ select uf.end_task(r,t,outcome,val,null) $$;

create or replace function uf.take_task(r uf.runs,queue_name text) returns jsonb language plpgsql set search_path=pg_catalog as $$
declare t uf.tasks; k text:=uf.ready(r.id,queue_name);
begin
 select * into t from uf.tasks where run_id=r.id and node=k;
 if not found then return '{}'::jsonb;end if;
 if t.attempts>t.retries then return uf.end_task(r,t,'lease_expired',null);end if;
 update uf.tasks set state='running',attempts=attempts+1,lease=gen_random_uuid(),
 lease_until=clock_timestamp()+interval '30 seconds'
 where run_id=r.id and node=k returning * into t;
 return uf.receipt(r)||jsonb_build_object('operation',r.operation,'task',t.op,'node',k,
 'lease',t.lease,'input',t.input,'attempt',t.attempts,'context',r.context||
 jsonb_strip_nulls(jsonb_build_object('traceparent',t.traceparent)));
end $$;

create or replace function uf.take_task(r uf.runs) returns jsonb
language sql volatile set search_path=pg_catalog as $$ select uf.take_task(r,'default') $$;

create or replace function uf.expand(r uf.runs,plan jsonb) returns jsonb language plpgsql set search_path=pg_catalog as $$
declare n jsonb;
begin
 if (plan->>'revision')::int is distinct from r.step then
   -- A sibling committed after the snapshot. Recompute from the latest results.
   update uf.runs set state='queued',attempts=0,lease=null,lease_until=null
   where id=r.id returning * into r;
   return uf.receipt(r);
 end if;
 for n in select jsonb_array_elements(plan->'tasks') loop
   if not (r.required ? (n->>'op')) or octet_length((n->'input')::text)>8192
      or exists(select 1 from jsonb_array_elements_text(n->'deps') d(k) where not exists(
         select 1 from uf.tasks where run_id=r.id and node=d.k and state in ('succeeded','failed')))
   then raise check_violation;end if;
   insert into uf.tasks(run_id,node,op,input,deps,bucket,width,retries,queue,traceparent)
   values(r.id,n->>'node',n->>'op',n->'input',array(select jsonb_array_elements_text(n->'deps')),
          n->>'bucket',(n->>'width')::int,(n->>'retry')::int,coalesce(n->>'queue','default'),uf.trace_parent(n->>'traceparent'));
 end loop;
 if (select count(*) from uf.tasks where run_id=r.id)>128 or not exists(
   select 1 from uf.tasks where run_id=r.id and state in ('queued','running'))
 then raise check_violation;end if;
 update uf.runs set attempts=0,lease=null,lease_until=null where id=r.id returning * into r;
 return uf.receipt(r);
exception when check_violation or unique_violation then
 update uf.runs set state='failed',failure='invalid_plan',lease=null,lease_until=null
 where id=r.id returning * into r;
 return uf.receipt(r);
end $$;

-- Extensions stage outputs here, inside the lease-fenced completion transaction.
create or replace function uf.commit_outputs(job uf.runs, outputs jsonb) returns void
language plpgsql set search_path=pg_catalog as $$
begin
 if outputs <> '[]'::jsonb then raise sqlstate 'PT422';end if;
end $$;
create or replace function uf.advance_lane(job uf.runs) returns void
language plpgsql set search_path=pg_catalog as $$
begin
 if job.lane is not null then
   update uf.lanes set completed=job.ordinal where id=job.lane and completed=job.ordinal-1;
   if not found then raise sqlstate 'PT409';end if;
 end if;
end $$;
-- Explicit operator disposition preserves job identity and history.
create or replace function api.uf_resolve(ref uuid,retry boolean) returns jsonb language plpgsql
security definer set search_path=pg_catalog as $$
declare r uf.runs;
begin
 select * into r from uf.runs where id=ref for update;
 if not found or r.lane is null or r.state not in ('failed','rejected')
 or r.failure='skipped' then raise sqlstate 'PT409';end if;
 if retry then
   if not uf.allowed(r) then raise insufficient_privilege;end if;
   update uf.runs set state='queued',attempts=0,failure=null,domain_error=null,
    due=clock_timestamp() where id=ref returning * into r;
 else
   perform uf.advance_lane(r);
   update uf.runs set state='rejected',failure='skipped' where id=ref returning * into r;
 end if;
 return uf.receipt(r);
end $$;
revoke execute on function api.uf_resolve(uuid,boolean) from public;
grant execute on function api.uf_resolve(uuid,boolean) to uf_service;

-- Optional queue keeps old one-argument callers on the default queue.
drop function if exists api.uf_claim(text);
create or replace function api.uf_claim(version text,queue_name text default 'default') returns jsonb
language plpgsql security definer set search_path=pg_catalog as $$
declare r uf.runs;
begin
 if queue_name is null or queue_name !~ '^[a-z0-9_.-]{1,64}$' then raise sqlstate 'PT422';end if;
 select candidate.* into r from uf.runs candidate where candidate.build=version and exists(
   select 1 from uf.dispatch d where d.run_id=candidate.id and d.queue=queue_name)
 order by candidate.due,candidate.id for update skip locked limit 1;
 if not found then return '{}'::jsonb; end if;
 -- The view reads another copy of the run. Recheck after taking the row lock:
 -- a concurrent completion may have committed since the candidate snapshot.
 if not exists(select 1 from uf.dispatch d where d.run_id=r.id and d.queue=queue_name)
 then return '{}'::jsonb;end if;
 if not uf.allowed(r) or r.attempts>r.retries then
   update uf.runs set state='failed',failure=case when not uf.allowed(r) then 'revoked' else 'lease_expired' end,
   lease=null,lease_until=null where id=r.id returning * into r;
   return uf.receipt(r);
 end if;
 if r.graph and r.state='running' and r.lease is null then return uf.take_task(r,queue_name);end if;
 update uf.runs set state='running',attempts=attempts+1,lease=gen_random_uuid(),
 lease_until=clock_timestamp()+interval '30 seconds' where id=r.id returning * into r;
 return uf.receipt(r)||jsonb_build_object('operation',r.operation,'step',r.step,
 'lease',r.lease,'input',r.checkpoint,'context',r.context,'attempt',r.attempts) ||
 case when r.graph then jsonb_build_object('previous', coalesce(
   (select jsonb_object_agg(node,to_jsonb(t)-'lease'-'lease_until'-'due'-'run_id') from uf.tasks t
   where run_id=r.id),'{}')) else '{}'::jsonb end;
end $$;

-- Replace the old four-argument RPC; the optional output list preserves old callers.
drop function if exists api.uf_finish(uuid,uuid,text,jsonb);
drop function if exists api.uf_finish(uuid,uuid,text,jsonb,jsonb);
create or replace function api.uf_finish(ref uuid,ticket uuid,outcome text,value jsonb,outputs jsonb default '[]',traceparent text default null)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare r uf.runs; t uf.tasks;
begin
 select * into r from uf.runs where id=ref for update;
 if found and r.graph and r.state in ('running','queued') and r.lease is distinct from ticket then
   select * into t from uf.tasks where run_id=r.id and lease=ticket and state='running';
   if not found or t.lease_until<=clock_timestamp() then raise sqlstate 'PT409';end if;
   if uf.allowed(r) then return uf.end_task(r,t,outcome,value,traceparent);end if;
   update uf.runs set state='failed',failure='revoked',lease=null,lease_until=null
     where id=r.id returning * into r;
   return uf.receipt(r);
 end if;
 if not found or ticket is null or r.state<>'running' or r.lease is distinct from ticket
 or r.lease_until<=clock_timestamp() then raise sqlstate 'PT409';end if;
 if not uf.allowed(r) then outcome:='revoked';end if;
 if r.graph and outcome='expand' then return uf.expand(r,value);end if;
 if r.graph and outcome='done' and exists(
    select 1 from uf.tasks where run_id=r.id and state in ('queued','running'))
 then raise sqlstate 'PT409';end if;
 if outcome='busy' then
   r.state:='queued';r.attempts:=r.attempts-1;r.due:=clock_timestamp()+interval '0.5 seconds';
 elsif outcome='next' then
   r.step:=r.step+1; r.checkpoint:=value; r.state:='queued'; r.attempts:=0;
 elsif outcome='done' then
   perform uf.commit_outputs(r,outputs);
   perform uf.advance_lane(r);
   r.state:='succeeded';r.result:=value;
 elsif outcome='domain_error' then r.state:='rejected';r.domain_error:=value;r.failure:=null;
 elsif outcome='exception' and r.attempts<=r.retries then
   r.state:='queued';r.due:=clock_timestamp()+interval '1 second'*r.attempts;
 else r.state:='failed';r.failure:=outcome; end if;
 update uf.runs set state=r.state,step=r.step,attempts=r.attempts,due=r.due,
 checkpoint=r.checkpoint,result=r.result,domain_error=r.domain_error,failure=r.failure,lease=null,lease_until=null
 where id=ref returning * into r;
 return uf.receipt(r);
end $$;
revoke execute on function api.uf_access(text),api.uf_submit(jsonb),api.uf_status(text,uuid),
 api.uf_decide(uuid,boolean),api.uf_claim(text,text),api.uf_finish(uuid,uuid,text,jsonb,jsonb,text) from public;
grant execute on function api.uf_access(text),api.uf_submit(jsonb),api.uf_status(text,uuid),
 api.uf_decide(uuid,boolean),api.uf_claim(text,text),api.uf_finish(uuid,uuid,text,jsonb,jsonb,text) to uf_service;

-- Older installations cannot silently run a typed graph as a linear chain.
create or replace function api.uf_submit_graph(data jsonb) returns jsonb language sql volatile
 security definer set search_path=pg_catalog as $$
 select api.uf_submit(data || '{"graph":true}'::jsonb)
$$;
revoke execute on function api.uf_submit_graph(jsonb) from public;
grant execute on function api.uf_submit_graph(jsonb) to uf_service;

notify pgrst,'reload schema';


-- KEDA uses a dedicated login granted this read-only role, never uf_service.
do $$begin if not exists(select 1 from pg_roles where rolname='uf_metrics') then
 create role uf_metrics nologin;end if;end $$;
grant usage on schema uf to uf_metrics;
create or replace function uf.queue_metrics(version text,queue_name text)
returns table(runnable bigint,running bigint,cleanup bigint,oldest_wait_seconds double precision)
language sql volatile security definer set search_path=pg_catalog as $$
 with ready as (
   select * from uf.dispatch where build=version and queue=queue_name
 ), active as (
   select r.id from uf.runs r where r.build=version and r.queue=queue_name
     and r.state='running' and r.lease_until>clock_timestamp()
   union all
   select r.id from uf.runs r join uf.tasks t on t.run_id=r.id
     where r.build=version and t.queue=queue_name and r.state in ('queued','running')
       and t.state='running' and t.lease_until>clock_timestamp()
 )
 select count(*) filter(where not cleanup), (select count(*) from active),
   count(*) filter(where cleanup),
   coalesce(greatest(0,extract(epoch from clock_timestamp()-min(due) filter(where not cleanup)))::double precision,0)
 from ready
$$;
revoke all on function uf.queue_metrics(text,text) from public;
grant execute on function uf.queue_metrics(text,text) to uf_metrics,uf_service;
create or replace function api.uf_queue_metrics(version text,queue_name text default 'default') returns jsonb
language sql volatile security definer set search_path=pg_catalog as $$
 select to_jsonb(m)||jsonb_build_object('build',version,'queue',queue_name)
 from uf.queue_metrics(version,queue_name) m
$$;
revoke all on function api.uf_queue_metrics(text,text) from public;
grant execute on function api.uf_queue_metrics(text,text) to uf_service;
notify pgrst,'reload schema';
