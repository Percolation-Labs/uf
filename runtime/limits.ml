open Lwt.Syntax

exception Busy
exception Oversize
exception Invalid_json

let request_bytes = 1024 * 1024
let response_bytes = 4 * request_bytes
let deadline = 30.
let serving = ref false

let stream_deadline () =
  match Sys.getenv_opt "UF_STREAM_DEADLINE" with
  | Some s -> (
      match float_of_string_opt (String.trim s) with
      | Some v when Float.is_finite v && v >= 1. && v <= 600. -> v
      | _ -> deadline)
  | None -> deadline

(* Only the main Lwt loop owns these counters. Never queue behind a full pool. *)
type gate = { capacity : int; mutable active : int }

let gate capacity = { capacity; active = 0 }
let requests = gate 32
let streams = gate 4
let slots = gate 4
let pulls = gate 4

let start_workers () =
  serving := true;
  Lwt_preemptive.init 0 (slots.capacity + pulls.capacity) prerr_endline

let acquire gate =
  if gate.active >= gate.capacity then raise Busy;
  gate.active <- gate.active + 1;
  fun () ->
    gate.active <- gate.active - 1;
    Lwt.return_unit

let within gate work =
  let release = acquire gate in
  Lwt.finalize work release

(* Retain the same pool reservation while detached work or a stream outlives
   its caller. Only the event loop updates the reference count. *)
type lease = { gates : gate list; mutable users : int }

let current : lease Lwt.key = Lwt.new_key ()

let reserve gates =
  if List.exists (fun g -> g.active >= g.capacity) gates then raise Busy;
  List.iter (fun g -> g.active <- g.active + 1) gates;
  { gates; users = 1 }

let release l () =
  l.users <- l.users - 1;
  if l.users = 0 then List.iter (fun g -> g.active <- g.active - 1) l.gates;
  Lwt.return_unit

let use gates work =
  let l = reserve gates in
  Lwt.with_value current (Some l) (fun () -> Lwt.finalize work (release l))

let retain work =
  match Lwt.get current with
  | None -> work
  | Some l ->
      l.users <- l.users + 1;
      fun arg ->
        Lwt.with_value current (Some l) (fun () -> Lwt.finalize (fun () -> work arg) (release l))

let offload gate f arg =
  if (not !serving) && Lwt.get current = None then Lwt.return (f arg)
  else
    let work x = within gate (fun () -> Lwt_preemptive.detach f x) in
    Lwt.protected (retain work arg)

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
