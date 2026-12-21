insert into uf.grants values
 ('sam','publish_payment','topic:payments.received:publish'),
 ('consumer','record','ledger:write'),
 ('consumer','audit','audit:write'),
 ('consumer','publish_recorded','topic:payments.recorded:publish');
