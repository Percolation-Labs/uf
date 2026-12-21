\getenv password POSTGRES_PASSWORD
create role authenticator noinherit login password :'password';
create role visitor nologin;
create role member_user nologin;
grant visitor, member_user to authenticator;
create schema api;
create schema uf;
alter default privileges revoke execute on functions from public;
grant usage on schema api to visitor,member_user;
create table uf.grants(subject text, fn text, scope text not null, primary key(subject,fn));
insert into uf.grants values
 ('sam','quote','quote:read'),('sam','installments','quote:read'),
 ('sam','normalize','quote:read'),('sam','estimate','quote:read'),
 ('sam','later','quote:read'),('sam','review','quote:read');
