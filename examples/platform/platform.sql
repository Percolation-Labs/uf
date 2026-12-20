-- Apply as schema owner after api, uf.grants and authenticator exist.
create role uf_service nologin;
grant uf_service to authenticator;
grant usage on schema api to uf_service;
create table uf.runs(
 id uuid primary key default gen_random_uuid(),
 principal text not null, operation text not null, request_key text not null,
 unique(principal,operation,request_key),
 graph boolean not null default false, build text not null, required jsonb not null, expires timestamptz not null,
 args jsonb not null, checkpoint jsonb not null, scheduled bigint,
 due timestamptz not null, state text not null check(state in
 ('waiting','queued','running','succeeded','failed','rejected')),
 step int not null default 0, attempts int not null default 0,
 retries int not null check(retries between 0 and 10),
 lease uuid, lease_until timestamptz, result jsonb, domain_error jsonb, failure text
);
alter table uf.runs add column if not exists domain_error jsonb;
create index uf_ready on uf.runs(build,due) where state in ('queued','running');
create table uf.events(
 event_id bigint generated always as identity primary key, run_id uuid references uf.runs,
 recorded_at timestamptz not null default clock_timestamp(), state text not null,
 step int not null, attempt int not null, failure text
);
-- A graph planner holds the run lease. Tasks have independent leases.
create table uf.tasks(
 run_id uuid references uf.runs, node text, primary key(run_id,node),
 op text not null, input jsonb not null, deps text[] not null,
 bucket text not null, width int not null check(width between 1 and 32),
 state text not null default 'queued' check(state in ('queued','running','succeeded','failed','cancelled')),
 attempts int not null default 0, retries int not null check(retries between 0 and 10),
 due timestamptz not null default clock_timestamp(), lease uuid, lease_until timestamptz,
 result jsonb, failure text
);
create index uf_tasks_ready on uf.tasks(run_id,due) where state in ('queued','running');
alter table uf.events add column node text;
create function uf.task_event() returns trigger language plpgsql set search_path=pg_catalog as $$
begin
 insert into uf.events(run_id,node,state,step,attempt,failure)
 values(new.run_id,new.node,new.state,0,new.attempts,new.failure);
 return new;
end $$;
create trigger task_transition after insert or update on uf.tasks
 for each row execute function uf.task_event();

create function uf.graph_status(ref uuid) returns jsonb language sql stable set search_path=pg_catalog as $$
 select jsonb_build_object(
 'tasks',coalesce((select jsonb_agg(jsonb_build_object('node',node,'operation',op,'depends_on',deps,
 'state',state,'attempts',attempts,'error',failure) order by node) from uf.tasks where run_id=ref),'[]'),
 'history',coalesce((select jsonb_agg(jsonb_build_object('node',node,'state',state,'at',recorded_at,
 'attempt',attempt,'error',failure) order by event_id) from uf.events where run_id=ref),'[]'))
$$;
create index uf_history on uf.events(run_id,event_id);

create function uf.log_event() returns trigger language plpgsql set search_path=pg_catalog as $$
begin
 insert into uf.events(run_id,state,step,attempt,failure)
 values(new.id,new.state,new.step,new.attempts,new.failure);
 if new.graph and new.state in ('failed','rejected') then
   update uf.tasks set state='cancelled',lease=null,lease_until=null
     where run_id=new.id and state in ('queued','running');
 end if;
 return new;
end $$;
create trigger transitions after insert or update on uf.runs
 for each row execute function uf.log_event();

create function api.uf_access(who text) returns jsonb language sql stable security definer
set search_path=pg_catalog as $$
 select coalesce(jsonb_object_agg(fn,scope),'{}') from uf.grants where subject=who
$$;
create function uf.allowed(job uf.runs) returns boolean language sql volatile
set search_path=pg_catalog as $$
 select job.expires > clock_timestamp() and api.uf_access(job.principal) @> job.required
$$;
create function uf.receipt(job uf.runs) returns jsonb language sql stable
set search_path=pg_catalog as $$
 select jsonb_build_object('operation',job.operation,'run_id',job.id,'state',job.state)
$$;

create function api.uf_submit(data jsonb) returns jsonb language plpgsql security definer
set search_path=pg_catalog as $$
declare r uf.runs; at_time bigint:=(data->>'at')::bigint;
begin
 if not (api.uf_access(data->>'subject') @> (data->'required'))
 or (data->>'expires')::bigint <= extract(epoch from clock_timestamp()) then raise insufficient_privilege; end if;
 if at_time is not null and at_time >= (data->>'expires')::bigint then raise sqlstate 'PT422';end if;
 insert into uf.runs(principal,operation,request_key,build,required,expires,args,checkpoint,scheduled,due,state,retries,graph)
 values(data->>'subject',data->>'operation',data->>'key',data->>'build',data->'required',
 to_timestamp((data->>'expires')::bigint),data->'args',data->'args',at_time,
 coalesce(to_timestamp(at_time),clock_timestamp()),
 case when (data->>'approval')::boolean then 'waiting' else 'queued' end,(data->>'retry')::int,coalesce((data->>'graph')::boolean,false))
 on conflict(principal,operation,request_key) do nothing returning * into r;
 if not found then
   select * into strict r from uf.runs where principal=data->>'subject'
    and operation=data->>'operation' and request_key=data->>'key';
   if r.args is distinct from (data->'args') or r.scheduled is distinct from at_time
    or r.build<>data->>'build' then raise sqlstate 'PT409'; end if;
 end if;
 return uf.receipt(r);
end $$;

create function api.uf_status(who text,ref uuid) returns jsonb language sql stable security definer
set search_path=pg_catalog as $$
 select uf.receipt(r)||jsonb_build_object('operation',operation,'step',step,
 'result',result,'domain_error',domain_error,'error',failure,'required',required)||case when r.graph then uf.graph_status(r.id) else '{}'::jsonb end from uf.runs r where id=ref and principal=who
$$;

create function api.uf_decide(ref uuid,approve boolean) returns jsonb language plpgsql security definer
set search_path=pg_catalog as $$
declare r uf.runs;
begin
 update uf.runs set state=case when approve then 'queued' else 'rejected' end
 where id=ref and state='waiting' returning * into r;
 if not found then raise sqlstate 'PT409';end if;
 return uf.receipt(r);
end $$;

-- All writers lock the parent first. Only materialize a task once its inputs exist.
create function uf.ready(ref uuid) returns text language sql volatile set search_path=pg_catalog as $$
 select t.node from uf.tasks t where t.run_id=ref and
 ((t.state='running' and t.lease_until<=clock_timestamp()) or
  (t.state='queued' and t.due<=clock_timestamp() and
   (t.bucket='' or (select count(*) from uf.tasks s where s.run_id=ref and s.bucket=t.bucket
                      and s.state='running') < t.width)))
 order by t.due,t.node limit 1
$$;

create function uf.end_task(r uf.runs,t uf.tasks,outcome text,val jsonb)
returns jsonb language plpgsql set search_path=pg_catalog as $$
begin
 if outcome='done' and octet_length(val::text)<=8192 then t.state:='succeeded';t.result:=val;
 elsif outcome='exception' and t.attempts<=t.retries then
   t.state:='queued';t.due:=clock_timestamp()+interval '1 second'*t.attempts;
 else t.state:='failed';t.failure:=case when outcome='done' then 'output_limit' else outcome end;
 end if;
 update uf.tasks set state=t.state,due=t.due,result=t.result,failure=t.failure,
 lease=null,lease_until=null where run_id=r.id and node=t.node;
 if t.state<>'queued' then
   update uf.runs set step=step+1,state=case when lease is null then 'queued' else state end
   where id=r.id returning * into r;
 end if;
 return uf.receipt(r);
end $$;

create function uf.take_task(r uf.runs) returns jsonb language plpgsql set search_path=pg_catalog as $$
declare t uf.tasks; k text:=uf.ready(r.id);
begin
 select * into t from uf.tasks where run_id=r.id and node=k;
 if not found then return '{}'::jsonb;end if;
 if t.attempts>t.retries then return uf.end_task(r,t,'lease_expired',null);end if;
 update uf.tasks set state='running',attempts=attempts+1,lease=gen_random_uuid(),
 lease_until=clock_timestamp()+interval '30 seconds'
 where run_id=r.id and node=k returning * into t;
 return uf.receipt(r)||jsonb_build_object('operation',r.operation,'task',t.op,'node',k,
 'lease',t.lease,'input',t.input);
end $$;

create function uf.expand(r uf.runs,plan jsonb) returns jsonb language plpgsql set search_path=pg_catalog as $$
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
   insert into uf.tasks(run_id,node,op,input,deps,bucket,width,retries)
   values(r.id,n->>'node',n->>'op',n->'input',array(select jsonb_array_elements_text(n->'deps')),
          n->>'bucket',(n->>'width')::int,(n->>'retry')::int);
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

create function api.uf_claim(version text) returns jsonb language plpgsql security definer
set search_path=pg_catalog as $$
declare r uf.runs;
begin
 select * into r from uf.runs where build=version and
 ((state='queued' and due<=clock_timestamp()) or
  (state='running' and lease_until<=clock_timestamp()) or
  (state='waiting' and expires<=clock_timestamp()) or
  (graph and state='running' and lease is null and uf.ready(id) is not null))
 order by due,id for update skip locked limit 1;
 if not found then return '{}'::jsonb; end if;
 if not uf.allowed(r) or r.attempts>r.retries then
   update uf.runs set state='failed',failure=case when not uf.allowed(r) then 'revoked' else 'lease_expired' end,
   lease=null,lease_until=null where id=r.id returning * into r;
   return uf.receipt(r);
 end if;
 if r.graph and r.state='running' and r.lease is null then return uf.take_task(r);end if;
 update uf.runs set state='running',attempts=attempts+1,lease=gen_random_uuid(),
 lease_until=clock_timestamp()+interval '30 seconds' where id=r.id returning * into r;
 return uf.receipt(r)||jsonb_build_object('operation',r.operation,'step',r.step,
 'lease',r.lease,'input',r.checkpoint) ||
 case when r.graph then jsonb_build_object('previous', coalesce(
   (select jsonb_object_agg(node,to_jsonb(t)-'lease'-'lease_until'-'due'-'run_id') from uf.tasks t
   where run_id=r.id),'{}')) else '{}'::jsonb end;
end $$;

create function api.uf_finish(ref uuid,ticket uuid,outcome text,value jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare r uf.runs; t uf.tasks;
begin
 select * into r from uf.runs where id=ref for update;
 if found and r.graph and r.state in ('running','queued') and r.lease is distinct from ticket then
   select * into t from uf.tasks where run_id=r.id and lease=ticket and state='running';
   if not found or t.lease_until<=clock_timestamp() then raise sqlstate 'PT409';end if;
   if uf.allowed(r) then return uf.end_task(r,t,outcome,value);end if;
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
 if outcome='next' then
   r.step:=r.step+1; r.checkpoint:=value; r.state:='queued'; r.attempts:=0;
 elsif outcome='done' then r.state:='succeeded';r.result:=value;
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
 api.uf_decide(uuid,boolean),api.uf_claim(text),api.uf_finish(uuid,uuid,text,jsonb) from public;
grant execute on function api.uf_access(text),api.uf_submit(jsonb),api.uf_status(text,uuid),
 api.uf_decide(uuid,boolean),api.uf_claim(text),api.uf_finish(uuid,uuid,text,jsonb) to uf_service;

-- Older installations cannot silently run a typed graph as a linear chain.
create function api.uf_submit_graph(data jsonb) returns jsonb language sql volatile
 security definer set search_path=pg_catalog as $$
 select api.uf_submit(data || '{"graph":true}'::jsonb)
$$;
revoke execute on function api.uf_submit_graph(jsonb) from public;
grant execute on function api.uf_submit_graph(jsonb) to uf_service;
