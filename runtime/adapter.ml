open Mcp_kit
open Lwt.Syntax
open Operation

let tool pending t =
  Tool.make ~description:t.description ~input_schema:t.input ~output_schema:t.output t.name
    (fun args ->
      pending :=
        Some
          (fun () ->
            let+ result = invoke t args in
            match result with
            | Error msg -> Tool.error_text msg
            | Ok value -> Tool.Typed.result Fun.id value);
      Error "deferred")

let describe entries = List.map (fun t -> Tool.to_yojson (tool (ref None) t)) entries
