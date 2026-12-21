\getenv password POSTGRES_PASSWORD
create role authenticator noinherit login password :'password';
create role visitor nologin;
create role member_user nologin;
grant visitor, member_user to authenticator;
create schema api;
create schema uf;
create schema bank;
alter default privileges revoke execute on functions from public;
grant usage on schema api to visitor,member_user;
create table uf.settings(key text primary key, value text not null);
create table uf.grants(subject text, fn text, scope text not null, primary key(subject,fn));
insert into uf.settings values ('currency','GBP');
insert into uf.grants values ('sam','double','quote:read'),('sam','get_account','accounts:read');
create table bank.accounts(id int primary key, owner text not null, balance int not null);
insert into bank.accounts values (1,'sam',100);

create function api.capabilities() returns jsonb language sql stable security definer
set search_path=pg_catalog as $$
 with claims as (select current_setting('request.jwt.claims',true)::jsonb j)
 select coalesce(jsonb_object_agg(g.fn,g.scope),'{}') from uf.grants g,claims
 where j->>'sub'=g.subject and j->>'iss'='uf-local' and j->>'aud'='uf'
 and (j->>'exp')::bigint>extract(epoch from statement_timestamp())
 and string_to_array(g.scope,' ') <@ string_to_array(j->>'scope',' ')
$$;
grant execute on function api.capabilities() to member_user;

create function api.get_account(account_id integer) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare result jsonb;
begin
 if not coalesce('accounts:read'=any(string_to_array(api.capabilities()->>'get_account',' ')),false) then
   raise insufficient_privilege;
 end if;
 select jsonb_build_object('owner',a.owner,'balance',a.balance,'currency',s.value)
 into result from bank.accounts a,uf.settings s where a.id=account_id and s.key='currency'
 and a.owner=current_setting('request.jwt.claims',true)::jsonb->>'sub';
 if result is null then raise sqlstate 'PT404' using message='missing'; end if;
 return result;
end $$;
comment on function api.get_account(integer) is 'Read your balance in the configured currency.';
grant execute on function api.get_account(integer) to member_user;

insert into uf.grants values
 ('sam','savings_timeline','planning:read'),
 ('sam','format_money','display:read'),
 ('sam','preview_debit','payments:preview');

create function api.preview_debit(account_id integer, amount integer) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog as $$
declare available integer;
begin
 if not coalesce('payments:preview'=any(string_to_array(api.capabilities()->>'preview_debit',' ')),false) then
   raise insufficient_privilege;
 end if;
 if amount is null or amount <= 0 then raise sqlstate 'PT422' using message='invalid amount'; end if;
 select a.balance into available from bank.accounts a
 where a.id=account_id and a.owner=current_setting('request.jwt.claims',true)::jsonb->>'sub';
 if not found then raise sqlstate 'PT404' using message='missing'; end if;
 return jsonb_build_object('outcome',case when available>=amount then 'covered' else 'shortfall' end,
                           'projected_balance',available-amount);
end $$;
comment on function api.preview_debit(integer,integer) is 'Preview a debit in whole credits against your balance without moving funds.';
grant execute on function api.preview_debit(integer,integer) to member_user;
