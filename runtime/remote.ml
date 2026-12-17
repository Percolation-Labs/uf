open Lwt.Syntax
open Mcp_kit

exception Rpc of int

let call base token name args =
  let headers =
    Cohttp.Header.of_list
      [ ("Authorization", "Bearer " ^ token); ("Content-Type", "application/json") ]
  in
  let body = Cohttp_lwt.Body.of_string (Yojson.Safe.to_string args) in
  Lwt_unix.with_timeout 5. (fun () ->
      let* r, body =
        Cohttp_lwt_unix.Client.post ~headers ~body (Uri.of_string (base ^ "/rpc/" ^ name))
      in
      let+ raw = Cohttp_lwt.Body.to_string body in
      match Cohttp.Response.status r |> Cohttp.Code.code_of_status with
      | 200 -> Yojson.Safe.from_string raw
      | (401 | 403 | 404 | 422) as status -> raise (Rpc status)
      | _ -> raise (Rpc 502))

(* Each request gets its own deferred call. The same MCP validator runs before HTTP and MCP. *)
let tool pending name description input output decode encode run =
  Tool.make ~description ~input_schema:(Schema.of_jsonschema input)
    ~output_schema:(Schema.of_jsonschema output) name (fun args ->
      match decode args with
      | Error _ -> Error "Invalid input"
      | Ok q ->
          pending :=
            Some
              (fun () ->
                let+ result = run q in
                let json = encode result in
                if Result.is_error (Schema.validate (Schema.of_jsonschema output) json) then
                  raise (Rpc 502);
                Tool.Typed.result Fun.id json);
          Error "deferred")
