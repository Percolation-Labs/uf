open Lwt.Syntax
open Yojson.Safe.Util
open Operation

let rpc name fields =
  if Page.durable then Remote.service Mounted.base name fields else raise (Remote.Rpc 404)

let fail status = raise (Remote.Rpc status)
let str j k = member k j |> to_string

let required t =
  Registry.required (Registry.all "") t
  |> List.map (fun op -> (op.name, `String op.scope))
  |> List.sort_uniq compare
  |> fun xs -> `Assoc xs

let submit (actor : Auth.actor) t args key at =
  let key =
    match key with
    | Some k
      when String.length k > 0
           && String.length k <= 128
           && String.for_all (fun c -> c >= '!' && c <= '~') k ->
        k
    | _ -> fail 400
  in
  let at =
    match (t.policy.execution, at) with
    | Scheduled, Some at -> (
        match int_of_string_opt at with
        | Some n when n >= 0 && n < actor.expires -> `Int n
        | _ -> fail 422)
    | Scheduled, None | _, Some _ -> fail 422
    | _, None -> `Null
  in
  rpc "submit"
    [
      ( "data",
        `Assoc
          [
            ("subject", `String actor.subject);
            ("expires", `Int actor.expires);
            ("operation", `String t.name);
            ("required", required t);
            ("args", args);
            ("key", `String key);
            ("build", `String Page.build);
            ("at", at);
            ("retry", `Int t.policy.retries);
            ("approval", `Bool t.policy.approval);
          ] );
    ]

let status (actor : Auth.actor) entries id =
  let+ doc = rpc "status" [ ("who", `String actor.subject); ("ref", `String id) ] in
  if doc = `Null then fail 404;
  let op = try Registry.find entries (str doc "operation") with Not_found -> fail 403 in
  if not (Policy.deferred op.policy && Yojson.Safe.equal (required op) (member "required" doc)) then
    fail 403;
  `Assoc (List.remove_assoc "required" (to_assoc doc))

let execute job =
  let entries = Registry.all "" in
  let root = Registry.find entries (str job "operation") in
  let targets = Registry.steps entries root @ [ root ] in
  let step = member "step" job |> to_int in
  let op = List.nth targets step in
  let+ result =
    Trace.span op.name "worker" Result.is_ok (fun () -> invoke op (member "input" job))
  in
  match result with
  | Error _ -> ("rejected_input", `Null)
  | Ok value -> ((if step + 1 = List.length targets then "done" else "next"), value)

let once ~continuous () =
  let* job = rpc "claim" [ ("version", `String Page.build) ] in
  if member "lease" job = `Null then Lwt.return job
  else
    let* outcome, value =
      Lwt.catch (fun () -> execute job) (fun _ -> Lwt.return ("exception", `Null))
    in
    let finish () =
      rpc "finish"
        [
          ("ref", member "run_id" job);
          ("ticket", member "lease" job);
          ("outcome", `String outcome);
          ("value", value);
        ]
    in
    Lwt.catch finish (function
      | Remote.Rpc 409 when continuous ->
          prerr_endline "uf: stale worker lease, dropping completion";
          Lwt.return (`Assoc [])
      | exn -> Lwt.fail exn)

let worker continuous =
  let step = once ~continuous in
  if continuous then Poll.run step else step ()
