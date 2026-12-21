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

let publication_key = function
  | Some k
    when String.length k > 0
         && String.length k <= 128
         && String.for_all (fun c -> c >= '!' && c <= '~') k ->
      k
  | _ -> fail 400

let publish (actor : Auth.actor) t args key =
  let topic = Option.get t.topic in
  let+ receipt =
    rpc "publish"
      [
        ( "data",
          `Assoc
            [
              ("subject", `String actor.subject);
              ("expires", `Int actor.expires);
              ("publisher", `String t.name);
              ("scope", `String t.scope);
              ("topic", Topic.describe topic);
              ("payload", args);
              ("key", `String (publication_key key));
              ("traceparent", Trace.capture ());
            ] );
      ]
  in
  Trace.annotate [ ("uf.event_id", str receipt "event_id"); ("uf.topic", topic.name) ];
  receipt

let submit (actor : Auth.actor) t args key at =
  let key = publication_key key in
  let at =
    match (t.policy.execution, at) with
    | Scheduled, Some at -> (
        match int_of_string_opt at with
        | Some n when n >= 0 && n < actor.expires -> `Int n
        | _ -> fail 422)
    | Scheduled, None | _, Some _ -> fail 422
    | _, None -> `Null
  in
  let+ receipt =
    rpc
      (if Option.is_some t.plan then "submit_graph" else "submit")
      [
        ( "data",
          `Assoc
            [
              ("subject", `String actor.subject);
              ("expires", `Int actor.expires);
              ("operation", `String t.name);
              ("traceparent", Trace.capture ());
              ("required", required t);
              ("args", args);
              ("key", `String key);
              ("build", `String Page.build);
              ("queue", `String (Policy.queue_name t.policy.context));
              ("at", at);
              ("retry", `Int (if Option.is_some t.plan then 2 else t.policy.retries));
              ("approval", `Bool t.policy.approval);
            ] );
      ]
  in
  Trace.annotate [ ("uf.run_id", str receipt "run_id") ];
  match receipt with
  | `Assoc fields -> `Assoc (("kind", `String "accepted") :: List.remove_assoc "kind" fields)
  | _ -> fail 502

let status (actor : Auth.actor) entries id =
  let+ doc = rpc "status" [ ("who", `String actor.subject); ("ref", `String id) ] in
  if doc = `Null then fail 404;
  let op = try Registry.find entries (str doc "operation") with Not_found -> fail 403 in
  if not (Policy.deferred op.policy && Yojson.Safe.equal (required op) (member "required" doc)) then
    fail 403;
  let fields = List.remove_assoc "required" (to_assoc doc) in
  match member "tasks" doc with
  | `List nodes -> `Assoc (("diagram", `String (Graph.diagram nodes)) :: fields)
  | _ -> `Assoc fields

let perform root op last job =
  let input = member "input" job in
  let context = Policy.combine root.policy.context op.policy.context in
  let+ result =
    Budget.run context input (fun () ->
        Trace.span (op.name ^ " execute") "worker" Result.is_ok (fun () -> invoke op input))
  in
  match result with
  | Error err when Option.is_none root.plan && root.policy.steps = [] ->
      ("domain_error", Domain.body err)
  | Error _ -> ("rejected_input", `Null)
  | Ok value -> ((if last then "done" else "next"), value)

let execute entries root job =
  match (root.plan, member "task" job) with
  | Some _, `String name when List.mem name root.policy.steps ->
      perform root (Registry.find entries name) true job
  | Some plan, `Null ->
      Lwt.catch
        (fun () ->
          Budget.run root.policy.context (member "input" job) (fun () ->
              Limits.blocking (Graph.advance entries root job) plan))
        (function
          | Limits.Busy -> Lwt.return ("busy", `Null) | _ -> Lwt.return ("invalid_plan", `Null))
  | None, `Null ->
      let targets = Registry.steps entries root @ [ root ] in
      let step = member "step" job |> to_int in
      perform root (List.nth targets step) (step + 1 = List.length targets) job
  | _ -> invalid_arg "Invalid task"

let queue () =
  let name = Option.value (Sys.getenv_opt "UF_QUEUE") ~default:"default" in
  if not (Policy.valid_queue name) then invalid_arg "Invalid worker queue";
  name

let queue_stats () =
  rpc "queue_metrics" [ ("version", `String Page.build); ("queue_name", `String (queue ())) ]

let attempt_metadata root job queue =
  let role, operation =
    match member "task" job with
    | `String name -> ("task", name)
    | _ when Option.is_some root.plan -> ("coordinate", root.name)
    | _ when member "delivery" (member "context" job) <> `Null -> ("consume", root.name)
    | _ -> ("job", root.name)
  in
  let label =
    Printf.sprintf "%s %s [%s] attempt %d" role operation queue (member "attempt" job |> to_int)
  in
  let links =
    match member "previous" job with
    | `Assoc rows ->
        List.filter_map
          (fun (_, row) -> Trace.json_parent (member "completion_traceparent" row))
          rows
    | _ -> []
  in
  let attributes =
    List.filter_map
      (fun (key, value) ->
        match value with
        | `String s -> Some (key, s)
        | `Int n -> Some (key, string_of_int n)
        | _ -> None)
      [
        ("uf.run_id", member "run_id" job);
        ("uf.node", member "node" job);
        ("uf.attempt", member "attempt" job);
        ("uf.operation", member "operation" job);
        ("uf.task", member "task" job);
        ("uf.event_id", member "delivery" (member "context" job));
        ("uf.topic", member "topic" (member "context" job));
        ("uf.subscription", member "subscription" (member "context" job));
        ("uf.queue", `String queue);
        ("uf.build", `String Page.build);
      ]
  in
  (label, links, attributes)

let outputs entries root job outcome value =
  match root.emits with
  | Some topic when outcome = "done" && member "delivery" (member "context" job) <> `Null ->
      let publisher = Event_registry.publisher entries topic in
      let values =
        match root.pipeline with None -> [ value ] | Some _ -> member "outputs" value |> to_list
      in
      `List
        (List.map
           (fun payload ->
             `Assoc
               [
                 ("topic", Topic.describe topic);
                 ("publisher", `String publisher.name);
                 ("scope", `String publisher.scope);
                 ("payload", payload);
                 ("traceparent", Trace.capture ());
               ])
           values)
  | _ -> `List []

let finish ~continuous ~attempt_ok job outcome value outputs =
  let complete outcome value outputs =
    attempt_ok := List.mem outcome [ "done"; "next"; "expand" ];
    Trace.annotate [ ("uf.outcome", outcome) ];
    rpc "finish"
      [
        ("ref", member "run_id" job);
        ("ticket", member "lease" job);
        ("outcome", `String outcome);
        ("value", value);
        ("outputs", outputs);
        ("traceparent", Trace.capture ());
      ]
  in
  let finish () =
    Lwt.catch
      (fun () -> complete outcome value outputs)
      (function
        | Remote.Rpc (403 | 422) when outputs <> `List [] ->
            complete "output_rejected" `Null (`List [])
        | exn -> Lwt.fail exn)
  in
  Lwt.catch finish (function
    | Remote.Rpc 409 when continuous ->
        prerr_endline "uf: stale worker lease, dropping completion";
        Lwt.return (`Assoc [])
    | exn -> Lwt.fail exn)

let once ~continuous () =
  let queue = queue () in
  let* job = rpc "claim" [ ("version", `String Page.build); ("queue_name", `String queue) ] in
  if member "lease" job = `Null then Lwt.return job
  else
    let entries = Registry.all "" in
    let root = Registry.find entries (str job "operation") in
    let label, links, attributes = attempt_metadata root job queue in
    let attempt_ok = ref true in
    Trace.with_parent
      (Trace.json_parent (member "traceparent" (member "context" job)))
      (fun () ->
        Trace.span ~attributes ~links ~kind:5 label "attempt"
          (fun result ->
            !attempt_ok
            && (not (List.mem (member "state" result) [ `String "failed"; `String "rejected" ]))
            && result <> `Assoc [])
          (fun () ->
            let* outcome, value =
              Lwt.catch
                (fun () ->
                  Topic_delivery.with_job ~subscription:root.subscription job
                    (fun () -> execute entries root job))
                (function
                  | Limits.Busy -> Lwt.return ("busy", `Null)
                  | Remote.Rpc 413 -> Lwt.return ("rejected_input", `Null)
                  | _ -> Lwt.return ("exception", `Null))
            in
            finish ~continuous ~attempt_ok job outcome value
              (outputs entries root job outcome value)))

let worker continuous =
  Limits.start_workers ();
  (* A timed-out thread can still own the next job's pool. Do not claim ahead. *)
  let step () = if Limits.slots.active > 0 then Lwt.return (`Assoc []) else once ~continuous () in
  if continuous then Poll.run step else step ()

let consumers ~size ~stopped =
  if size > 0 && not Page.durable then invalid_arg "Consumers require durable storage";
  Poll.pool ~size ~stopped (fun () ->
      if Limits.slots.active >= Limits.slots.capacity then Lwt.return (`Assoc [])
      else once ~continuous:true ())

let observe once =
  if Trace.endpoint "metrics" = None then invalid_arg "Configure an OTLP metrics endpoint";
  let sample () =
    let+ stats = queue_stats () in
    Trace.queue_metrics stats
  in
  if once then sample ()
  else
    Poll.with_stop (fun stopped ->
        let rec loop () =
          if not (Lwt.is_sleeping stopped) then Lwt.return_unit
          else
            let* () = Lwt.catch sample (fun _ -> Lwt.return_unit) in
            let* () = Lwt.pick [ Lwt.protected stopped; Lwt_unix.sleep 15. ] in
            loop ()
        in
        loop ())
