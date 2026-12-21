-- Optional topic adapter. Install after platform.sql. One application per UF schema.
create table if not exists uf.topics(
 name text primary key, version int not null check(version>0), schema jsonb not null,
 publisher text not null, scope text not null, position bigint not null default 0
);
create table if not exists uf.subscriptions(
 name text primary key references uf.lanes(id), topic text not null references uf.topics,
 operation text not null, principal text not null, required jsonb not null,
 build text not null, retries int not null, emits jsonb, active boolean not null default true
);
alter table uf.subscriptions add column if not exists batch boolean not null default false;
alter table uf.subscriptions add column if not exists queue text not null default 'default'
 check(queue ~ '^[a-z0-9_.-]{1,64}$');
create table if not exists uf.publications(
 id uuid primary key default gen_random_uuid(), topic text not null references uf.topics,
 version int not null, position bigint not null, producer text not null, request_key text not null,
 payload jsonb not null, cause uuid references uf.publications,
 unique(topic,position), unique(topic,version,producer,request_key),
 created_at timestamptz not null default clock_timestamp()
);
alter table uf.publications add column if not exists traceparent text;
create table if not exists uf.deliveries(
 subscription text references uf.subscriptions, event uuid references uf.publications,
 run_id uuid not null unique references uf.runs, primary key(subscription,event)
);

-- Registration is explicit. Replicas and restarts do not register new consumers.
create or replace function api.uf_activate(manifest jsonb,subject text) returns jsonb
language plpgsql security definer set search_path=pg_catalog as $$
declare d jsonb; t uf.topics; s uf.subscriptions; lane uf.lanes;
begin
 if exists(select 1 from uf.subscriptions saved where saved.active and not exists(
   select 1 from jsonb_array_elements(manifest->'subscriptions') item where item->>'name'=saved.name))
 then raise sqlstate 'PT409';end if;
 if subject='' or jsonb_array_length(manifest->'subscriptions')>128 then raise sqlstate 'PT422';end if;
 -- A single transaction serializes changes to this application's saved registry.
 lock table uf.topics in share row exclusive mode;
 for d in select jsonb_array_elements(manifest->'topics') loop
   select * into t from uf.topics where name=d->'topic'->>'name' for update;
   if found and (t.version<>(d->'topic'->>'version')::int or t.schema<>d->'topic'->'schema')
   then raise sqlstate 'PT409';end if;
   insert into uf.topics(name,version,schema,publisher,scope)
   values(d->'topic'->>'name',(d->'topic'->>'version')::int,d->'topic'->'schema',d->>'publisher',d->>'scope')
   on conflict(name) do update set publisher=excluded.publisher,scope=excluded.scope;
 end loop;
 for d in select jsonb_array_elements(manifest->'subscriptions') loop
   select * into strict t from uf.topics where name=d->'topic'->>'name' for update;
   select * into s from uf.subscriptions where name=d->>'name' for update;
   if found and (not s.active or s.topic<>t.name or s.operation<>d->>'operation' or s.principal<>subject)
   then raise sqlstate 'PT409';end if;
   if found and s.build<>manifest->>'build' and exists(
     select 1 from uf.runs r join uf.lanes l on l.id=r.lane
       where r.lane=s.name and r.ordinal>l.completed)
   then raise sqlstate 'PT409';end if;
   if not (api.uf_access(subject) @> (d->'required')) then raise insufficient_privilege;end if;
   insert into uf.lanes(id,completed) values(d->>'name',t.position) on conflict do nothing;
   insert into uf.subscriptions(name,topic,operation,principal,required,build,retries,emits,batch,queue)
   values(d->>'name',t.name,d->>'operation',subject,d->'required',manifest->>'build',
    (d->>'retry')::int,nullif(d->'emits','null'::jsonb),coalesce((d->>'batch')::boolean,false),coalesce(d->>'queue','default'))
   on conflict(name) do update set required=excluded.required,build=excluded.build,
    retries=excluded.retries,emits=excluded.emits,batch=excluded.batch,queue=excluded.queue;
 end loop;
 return jsonb_build_object('build',manifest->>'build','activated',jsonb_array_length(manifest->'subscriptions'));
end $$;

create or replace function uf.publication_receipt(e uf.publications) returns jsonb
language sql stable set search_path=pg_catalog as $$
 select jsonb_build_object('event_id',e.id,'topic',e.topic,'version',e.version,'position',e.position::text)
$$;

-- Same enqueue primitive as an ordinary submission; no second executor or router.
create or replace function uf.publish(data jsonb,cause uuid default null) returns jsonb
language plpgsql set search_path=pg_catalog as $$
declare t uf.topics; s uf.subscriptions; e uf.publications; receipt jsonb;
begin
 if octet_length((data->'payload')::text)>8192 or jsonb_typeof(data->'payload')<>'object'
 or length(data->>'key') not between 1 and 256 then raise sqlstate 'PT422';end if;
 select * into t from uf.topics where name=data->'topic'->>'name' for update;
 if not found then raise sqlstate 'PT404';end if;
 if t.version<>(data->'topic'->>'version')::int or t.schema<>data->'topic'->'schema'
 or t.publisher<>data->>'publisher' or t.scope<>data->>'scope' then raise sqlstate 'PT409';end if;
 if (api.uf_access(data->>'subject')->>t.publisher) is distinct from t.scope
 then raise insufficient_privilege;end if;
 select * into e from uf.publications where topic=t.name and version=t.version
   and producer=data->>'subject' and request_key=data->>'key';
 if found then
   if e.payload<>data->'payload' or e.cause is distinct from cause then raise sqlstate 'PT409';end if;
   return uf.publication_receipt(e);
 end if;
 if (select count(*) from uf.subscriptions where active and topic=t.name)>128 then raise sqlstate 'PT422';end if;
 if exists(select 1 from uf.subscriptions pending join uf.lanes l on l.id=pending.name
    where pending.active and pending.topic=t.name and t.position-l.completed>=4096) then raise sqlstate 'PT503';end if;
 update uf.topics set position=position+1 where name=t.name returning * into t;
 insert into uf.publications(topic,version,position,producer,request_key,payload,cause,traceparent)
 values(t.name,t.version,t.position,data->>'subject',data->>'key',data->'payload',cause,uf.trace_parent(data->>'traceparent'))
 returning * into e;
 for s in select * from uf.subscriptions where active and topic=t.name order by name loop
   receipt:=uf.enqueue(jsonb_build_object('subject',s.principal,'operation',s.operation,
     'key','event:'||s.name||':'||e.id,'build',s.build,'required',s.required,
     'traceparent',e.traceparent,'queue',s.queue,'expires',253402300799,'args',e.payload,'retry',s.retries,'approval',false,
     'lane',s.name,'ordinal',e.position,'context',jsonb_build_object('delivery',e.id,'topic',e.topic,'subscription',s.name)));
   insert into uf.deliveries(subscription,event,run_id)
     values(s.name,e.id,(receipt->>'run_id')::uuid);
 end loop;
 return uf.publication_receipt(e);
end $$;

create or replace function api.uf_publish(data jsonb) returns jsonb language plpgsql
security definer set search_path=pg_catalog as $$
begin
 if (data->>'expires')::bigint<=extract(epoch from clock_timestamp()) then raise insufficient_privilege;end if;
 return uf.publish(data);
end $$;

-- Completion holds the run lock and has already rechecked its lease and grants.
create or replace function uf.commit_outputs(job uf.runs,outputs jsonb) returns void
language plpgsql set search_path=pg_catalog as $$
declare s uf.subscriptions; output jsonb; ordinal bigint; total bigint := 0;
begin
 if job.context->>'delivery' is null then
   if outputs<>'[]'::jsonb then raise sqlstate 'PT422';end if;
   return;
 end if;
 select * into strict s from uf.subscriptions where name=job.lane;
 if s.emits is null then
   if outputs<>'[]'::jsonb then raise sqlstate 'PT422';end if;
 else
   if jsonb_typeof(outputs) is distinct from 'array' then raise sqlstate 'PT422';end if;
   if (not s.batch and jsonb_array_length(outputs)<>1) or jsonb_array_length(outputs)>128
   then raise sqlstate 'PT422';end if;
   for output,ordinal in select value, ordinality from jsonb_array_elements(outputs) with ordinality loop
     if output->'topic' is distinct from s.emits then raise sqlstate 'PT422';end if;
     total := total + octet_length((output->'payload')::text);
     if total>65536 then raise sqlstate 'PT422';end if;
     if not (job.required @> jsonb_build_object(output->>'publisher',output->>'scope'))
     then raise insufficient_privilege;end if;
     perform uf.publish(output||jsonb_build_object('subject',job.principal,
       'key','delivery:'||job.id||case when s.batch then ':'||ordinal else '' end),
       (job.context->>'delivery')::uuid);
   end loop;
 end if;
end $$;

create or replace function api.uf_subscriptions() returns jsonb language sql stable security definer
set search_path=pg_catalog as $$
 select coalesce(jsonb_agg(jsonb_build_object('name',s.name,'topic',s.topic,'operation',s.operation,
   'subject',s.principal,'build',s.build,'active',s.active,'completed',l.completed::text,'lag',(case when s.active then t.position-l.completed else 0 end)::text,
   'head',(select uf.receipt(r)||jsonb_build_object('error',r.failure,'domain_error',r.domain_error,
             'event_id',r.context->'delivery') from uf.runs r
             where r.lane=s.name and r.ordinal=l.completed+1)) order by s.name),'[]')
 from uf.subscriptions s join uf.lanes l on l.id=s.name join uf.topics t on t.name=s.topic
$$;
revoke execute on function api.uf_activate(jsonb,text),api.uf_publish(jsonb),api.uf_subscriptions() from public;
grant execute on function api.uf_activate(jsonb,text),api.uf_publish(jsonb),api.uf_subscriptions() to uf_service;

create or replace function api.uf_retire(name text) returns jsonb language plpgsql
security definer set search_path=pg_catalog as $$
declare s uf.subscriptions;
begin
 select * into s from uf.subscriptions where subscriptions.name=uf_retire.name;
 if not found then raise sqlstate 'PT404';end if;
 perform 1 from uf.topics where topics.name=s.topic for update;
 if exists(select 1 from uf.runs r join uf.lanes l on l.id=r.lane
   where r.lane=s.name and r.ordinal>l.completed) then raise sqlstate 'PT409';end if;
 update uf.subscriptions set active=false where subscriptions.name=s.name;
 return jsonb_build_object('retired',s.name);
end $$;
revoke execute on function api.uf_retire(text) from public;
grant execute on function api.uf_retire(text) to uf_service;
notify pgrst,'reload schema';
