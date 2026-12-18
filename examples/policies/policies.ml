let standard = Policy.security (Security.require [ "staff" ])
let finance = Security.require [ "finance:access" ]
let compute = Pool.named "compute" ~concurrency:1 ~timeout:5 ~max_input_bytes:4096
let reporting = Policy.create ~security:finance ~pool:compute
