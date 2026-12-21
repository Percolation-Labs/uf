insert into uf.grants values
 ('sam','publish_reading','topic:sensors.readings:publish'),
 ('consumer','remember','memory:write')
on conflict (subject,fn) do update set scope=excluded.scope;
