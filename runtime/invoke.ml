open Lwt.Syntax
open Operation

type response =
  | Value of json
  | Pending of json
  | Rejected of json option
  | Failed of string
  | Items of ((string -> unit Lwt.t) -> unit Lwt.t)

let rec write emit items =
  let* item = Limits.pull items in
  match item with
  | Seq.Nil -> Lwt.return_unit
  | Seq.Cons (json, rest) ->
      let* () = emit (Yojson.Safe.to_string json ^ "\n") in
      let* () = Lwt.pause () in
      write emit rest

let rec write_lwt emit check stream =
  let* item = Lwt_stream.get stream in
  match item with
  | None -> Lwt.return_unit
  | Some json ->
      let checked = check json in
      let* () = emit (Yojson.Safe.to_string checked ^ "\n") in
      write_lwt emit check stream

let call actor entries name args key at =
  Auth.with_actor actor (fun () ->
      let t = try Registry.find entries name with Not_found -> raise (Remote.Rpc 403) in
      let context = t.policy.context in
      Budget.run ~stream:(Option.is_some t.stream) context args (fun () ->
          let+ result =
            Trace.span
              ~attributes:
                [
                  ("uf.operation", name);
                  ("uf.build", Page.build);
                  ("uf.queue", Policy.queue_name t.policy.context);
                ]
              ~kind:(if t.topic <> None || Policy.deferred t.policy then 4 else 1)
              (name
              ^
              if t.topic <> None then " publish"
              else if Policy.deferred t.policy then " submit"
              else "")
              (Policy.mode t.policy) Result.is_ok
              (fun () ->
                if Result.is_error (Mcp_kit.Schema.validate_input t.input args) then
                  Lwt.return (Error (Domain.Invalid "Invalid arguments"))
                else if t.topic <> None then (
                  if at <> None then raise (Remote.Rpc 422);
                  let+ receipt = Jobs.publish actor t args key in
                  Ok (Value receipt))
                else if Policy.deferred t.policy then
                  let+ receipt = Jobs.submit actor t args key at in
                  Ok (Pending receipt)
                else
                  match t.stream with
                  | None ->
                      let+ result = invoke t args in
                      Result.map (fun j -> Value j) result
                  | Some stream ->
                      let check item =
                        if Result.is_error (Mcp_kit.Schema.validate t.output item) then
                          raise (Remote.Rpc 502)
                        else item
                      in
                      let+ result = stream args in
                      Result.map
                        (fun source ->
                          Items
                            (fun emit ->
                              Auth.with_actor actor (fun () ->
                                  Budget.timed context (fun () ->
                                      match source with
                                      | Operation.Sync_seq items -> write emit (Seq.map check items)
                                      | Operation.Async_stream items -> write_lwt emit check items))))
                        result)
          in
          (* Transfer the lease only after all asynchronous setup, including tracing. *)
          Result.map
            (function
              | Items send -> Items (Limits.retain send)
              | (Value _ | Pending _ | Rejected _ | Failed _) as response -> response)
            result))

let resume actor entries name id =
  let open Lwt.Syntax in
  let t = try Registry.find entries name with Not_found -> raise (Remote.Rpc 404) in
  if not (Policy.deferred t.policy) then raise (Remote.Rpc 404);
  let+ doc = Jobs.status actor entries id in
  if Yojson.Safe.Util.member "operation" doc <> `String name then raise (Remote.Rpc 404);
  let field = Yojson.Safe.Util.member in
  match field "state" doc with
  | `String ("queued" | "waiting" | "running") ->
      Pending
        (`Assoc
           [
             ("kind", `String "accepted");
             ("operation", `String name);
             ("run_id", `String id);
             ("state", field "state" doc);
           ])
  | `String "succeeded" ->
      let result = field "result" doc in
      if Result.is_error (Mcp_kit.Schema.validate t.output result) then raise (Remote.Rpc 502);
      Value result
  | `String "rejected" -> (
      match field "domain_error" doc with
      | `Null -> Rejected None
      | body ->
          if Result.is_error (Mcp_kit.Schema.validate (Domain.schema t.errors) body) then
            raise (Remote.Rpc 502);
          Rejected (Some body))
  | `String "failed" -> (
      match field "error" doc with `String message -> Failed message | _ -> Failed "Run failed")
  | _ -> raise (Remote.Rpc 502)
