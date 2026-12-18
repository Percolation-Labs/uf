type t = { name : string; gate : Limits.gate; timeout : int; max_input_bytes : int }

let names = Hashtbl.create 8

let check label ceiling value =
  if value < 1 || value > ceiling then
    invalid_arg (Printf.sprintf "%s must be between 1 and %d" label ceiling);
  value

let named ?(max_input_bytes = Limits.request_bytes) ~concurrency ~timeout name =
  if (not (Security.valid name)) || Hashtbl.mem names name then
    invalid_arg ("Invalid or duplicate pool name: " ^ name);
  Hashtbl.add names name ();
  let gate = Limits.gate (check "concurrency" Limits.requests.capacity concurrency) in
  let timeout = check "timeout" (int_of_float Limits.deadline) timeout in
  let max_input_bytes = check "max_input_bytes" Limits.request_bytes max_input_bytes in
  { name; gate; timeout; max_input_bytes }

let create ~concurrency ~timeout ~max_input_mb =
  let mb = check "max_input_mb" (Limits.request_bytes / 1048576) max_input_mb in
  named ~concurrency ~timeout ~max_input_bytes:(mb * 1048576)
    ("pool_" ^ string_of_int (1 + Hashtbl.length names))

let describe p = `Assoc [ ("name", `String p.name); ("concurrency", `Int p.gate.capacity) ]
