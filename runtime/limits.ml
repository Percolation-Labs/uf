open Lwt.Syntax

exception Busy
exception Oversize
exception Invalid_json

let request_bytes = 1024 * 1024
let response_bytes = 4 * request_bytes
let deadline = 30.
let serving = ref false

(* Only the main Lwt loop owns these counters. Never queue behind a full pool. *)
type gate = { capacity : int; mutable active : int }

let gate capacity = { capacity; active = 0 }
let requests = gate 32
let streams = gate 4
let slots = gate 4
let pulls = gate 4

let acquire gate =
  if gate.active >= gate.capacity then raise Busy;
  gate.active <- gate.active + 1;
  fun () ->
    gate.active <- gate.active - 1;
    Lwt.return_unit

let within gate work =
  let release = acquire gate in
  Lwt.finalize work release

(* A caller timing out cannot stop an OS thread. Release its slot on real completion. *)
let offload gate f arg =
  if not !serving then Lwt.return (f arg)
  else Lwt.protected (within gate (fun () -> Lwt_preemptive.detach f arg))

let blocking f arg = offload slots f arg
let pull seq = offload pulls seq ()

let add buf limit chunk =
  if String.length chunk > limit - Buffer.length buf then raise Oversize;
  Buffer.add_string buf chunk

let request req =
  let buf = Buffer.create 4096 in
  let rec read () =
    let* chunk = Lwt.protected (Dream.read (Dream.server_stream req)) in
    match chunk with
    | None -> Lwt.return (Buffer.contents buf)
    | Some chunk ->
        add buf request_bytes chunk;
        read ()
  in
  read ()

let response body =
  let buf = Buffer.create 4096 in
  let+ () = Lwt_stream.iter (add buf response_bytes) (Cohttp_lwt.Body.to_stream body) in
  Buffer.contents buf

let parse raw =
  if not (String.is_valid_utf_8 raw) then raise Invalid_json;
  let rec check depth value =
    if depth > 64 then raise Invalid_json;
    match value with
    | `Assoc fields ->
        let seen = Hashtbl.create 8 in
        List.iter
          (fun (key, v) ->
            if Hashtbl.mem seen key then raise Invalid_json;
            Hashtbl.add seen key ();
            check (depth + 1) v)
          fields
    | `List items -> List.iter (check (depth + 1)) items
    | `Float x when not (Float.is_finite x) -> raise Invalid_json
    | _ -> ()
  in
  let value =
    try Yojson.Safe.from_string raw
    with Yojson.Json_error _ | Stack_overflow -> raise Invalid_json
  in
  check 0 value;
  value
