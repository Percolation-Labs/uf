open Mcp_kit
open Lwt.Syntax
open Operation

let mcp_outcome t = function
  | Invoke.Value result when not (Policy.deferred t.policy) -> result
  | Invoke.Pending receipt ->
      let name = t.name in
      `Assoc
        [
          ("kind", `String "pending");
          ("operation", `String name);
          ("run_id", Yojson.Safe.Util.member "run_id" receipt);
          ("state", Yojson.Safe.Util.member "state" receipt);
        ]
  | Invoke.Value result ->
      `Assoc [ ("kind", `String "completed"); ("operation", `String t.name); ("result", result) ]
  | Invoke.Rejected (Some error) ->
      `Assoc [ ("kind", `String "rejected"); ("operation", `String t.name); ("domain_error", error) ]
  | Invoke.Rejected None ->
      `Assoc [ ("kind", `String "declined"); ("operation", `String t.name); ("reason", `String "approval") ]
  | Invoke.Failed _ -> invalid_arg "MCP failures are returned as tool errors"
  | Invoke.Items _ -> invalid_arg "Streams are not MCP tools"


let tool pending dispatch resume t =
  let input_schema = Operation.input_schema t (Contract.invocation_input t) in
  Tool.make ~description:t.description ~input_schema ~output_schema:(Contract.invocation_output t) t.name
    (fun input ->
      let run_id = if Policy.deferred t.policy then Contract.resume_id input else `Null in
      let run =
        match run_id with
        | `String id -> Lwt.map Result.ok (resume t.name id)
        | `Null ->
            let args, key, at = Contract.split t input in
            dispatch t.name args key at
        | _ -> Lwt.return (Error (Domain.Invalid "Invalid run_id"))
      in
      pending :=
        Some
          (fun () ->
            let+ result = run in
            match result with
            | Error (Domain.Invalid msg) -> Tool.error_text msg
            | Error (Domain.Rejected _ as err) ->
                {
                  (Tool.error_text (Domain.render err)) with
                  structured_content = Some (Domain.body err);
                }
            | Ok (Invoke.Failed message) -> Tool.error_text message
            | Ok (Invoke.Items _) -> Tool.error_text "Use HTTP streaming"
            | Ok outcome -> Tool.Typed.result Fun.id (mcp_outcome t outcome));
      Error "deferred")

let tools entries = List.filter (fun t -> Policy.mcp t.policy) entries

let describe entries =
  let disabled _ _ _ _ = invalid_arg "build" in
  let unavailable _ _ = Lwt.return (Invoke.Failed "Build-only adapter") in
  List.map (fun t -> Tool.to_yojson (tool (ref None) disabled unavailable t)) (tools entries)
