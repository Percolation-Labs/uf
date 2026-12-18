open Mcp_kit
open Lwt.Syntax
open Operation

let tool pending dispatch t =
  let input_schema = Operation.input_schema t (Contract.input t) in
  Tool.make ~description:t.description ~input_schema ~output_schema:(Contract.output t) t.name
    (fun input ->
      let args, key, at = Contract.split t input in
      pending :=
        Some
          (fun () ->
            let+ result = dispatch t.name args key at in
            match result with
            | Error (Domain.Invalid msg) -> Tool.error_text msg
            | Error (Domain.Rejected _ as err) ->
                {
                  (Tool.error_text (Domain.render err)) with
                  structured_content = Some (Domain.body err);
                }
            | Ok (Invoke.Value (_, value)) -> Tool.Typed.result Fun.id value
            | Ok (Invoke.Items _) -> Tool.error_text "Use HTTP streaming");
      Error "deferred")

let tools entries = List.filter (fun t -> Policy.mcp t.policy) entries

let describe entries =
  let disabled _ _ _ _ = invalid_arg "build" in
  List.map (fun t -> Tool.to_yojson (tool (ref None) disabled t)) (tools entries)
