-- Apply as schema owner after api, uf.grants and authenticator exist.
create role uf_service nologin;
grant uf_service to authenticator;
grant usage on schema api to uf_service;
create table uf.runs(
 id uuid primary key default gen_random_uuid(),
 principal text not null, operation text not null, request_key text not null,
 unique(principal,operation,request_key),
 build text not null, required jsonb not null, expires timestamptz not null,
 args jsonb not null, checkpoint jsonb not null, scheduled bigint,
 due timestamptz not null, state text not null check(state in
 ('waiting','queued','running','succeeded','failed','rejected')),
 step int not null default 0, attempts int not null default 0,
 retries int not null check(retries between 0 and 10),
 lease uuid, lease_until timestamptz, result jsonb, failure text
);
create index uf_ready on uf.runs(build,due) where state in ('queued','running');
create table uf.events(
 event_id bigint generated always as identity primary key, run_id uuid references uf.runs,
 recorded_at timestamptz not null default clock_timestamp(), state text not null,
 step int not null, attempt int not null, failure text
);
create function uf.log_event() returns trigger language plpgsql set search_path=pg_catalog as $$
begin
 insert into uf.events(run_id,state,step,attempt,failure)
 values(new.id,new.state,new.step,new.attempts,new.failure);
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
 select jsonb_build_object('run_id',job.id,'state',job.state)
$$;

create function api.uf_submit(data jsonb) returns jsonb language plpgsql security definer
set search_path=pg_catalog as $$
declare r uf.runs; at_time bigint:=(data->>'at')::bigint;
begin
 if not (api.uf_access(data->>'subject') @> (data->'required'))
 or (data->>'expires')::bigint <= extract(epoch from clock_timestamp()) then raise insufficient_privilege; end if;
 if at_time is not null and at_time >= (data->>'expires')::bigint then raise sqlstate 'PT422';end if;
 insert into uf.runs(principal,operation,request_key,build,required,expires,args,checkpoint,scheduled,due,state,retries)
 values(data->>'subject',data->>'operation',data->>'key',data->>'build',data->'required',
 to_timestamp((data->>'expires')::bigint),data->'args',data->'args',at_time,
 coalesce(to_timestamp(at_time),clock_timestamp()),
 case when (data->>'approval')::boolean then 'waiting' else 'queued' end,(data->>'retry')::int)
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
 'result',result,'error',failure,'required',required) from uf.runs r where id=ref and principal=who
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

create function api.uf_claim(version text) returns jsonb language plpgsql security definer
set search_path=pg_catalog as $$
declare r uf.runs;
begin
 select * into r from uf.runs where build=version and
 ((state='queued' and due<=clock_timestamp()) or
  (state='running' and lease_until<=clock_timestamp()) or
  (state='waiting' and expires<=clock_timestamp()))
 order by due,id for update skip locked limit 1;
 if not found then return '{}'::jsonb; end if;
 if not uf.allowed(r) or r.attempts>r.retries then
   update uf.runs set state='failed',failure=case when not uf.allowed(r) then 'revoked' else 'lease_expired' end,
   lease=null,lease_until=null where id=r.id returning * into r;
   return uf.receipt(r);
 end if;
 update uf.runs set state='running',attempts=attempts+1,lease=gen_random_uuid(),
 lease_until=clock_timestamp()+interval '30 seconds' where id=r.id returning * into r;
 return uf.receipt(r)||jsonb_build_object('operation',r.operation,'step',r.step,
 'lease',r.lease,'input',r.checkpoint);
end $$;

create function api.uf_finish(ref uuid,ticket uuid,outcome text,value jsonb)
returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare r uf.runs;
begin
 select * into r from uf.runs where id=ref for update;
 if not found or r.state<>'running' or r.lease is distinct from ticket
 or r.lease_until<=clock_timestamp() then raise sqlstate 'PT409';end if;
 if not uf.allowed(r) then outcome:='revoked';end if;
 if outcome='next' then
   r.step:=r.step+1; r.checkpoint:=value; r.state:='queued'; r.attempts:=0;
 elsif outcome='done' then r.state:='succeeded';r.result:=value;
 elsif outcome='exception' and r.attempts<=r.retries then
   r.state:='queued';r.due:=clock_timestamp()+interval '1 second'*r.attempts;
 else r.state:='failed';r.failure:=outcome; end if;
 update uf.runs set state=r.state,step=r.step,attempts=r.attempts,due=r.due,
 checkpoint=r.checkpoint,result=r.result,failure=r.failure,lease=null,lease_until=null
 where id=ref returning * into r;
 return uf.receipt(r);
end $$;
revoke execute on function api.uf_access(text),api.uf_submit(jsonb),api.uf_status(text,uuid),
 api.uf_decide(uuid,boolean),api.uf_claim(text),api.uf_finish(uuid,uuid,text,jsonb) from public;
grant execute on function api.uf_access(text),api.uf_submit(jsonb),api.uf_status(text,uuid),
 api.uf_decide(uuid,boolean),api.uf_claim(text),api.uf_finish(uuid,uuid,text,jsonb) to uf_service;
