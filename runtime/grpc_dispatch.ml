open Lwt.Syntax
open Yojson.Safe.Util

let rec to_safe (json : Ocaml_protoc_plugin.Json.t) : Yojson.Safe.t =
  match json with
  | `Null -> `Null
  | `Bool value -> `Bool value
  | `Int value -> `Int value
  | `Float value -> `Float value
  | `String value -> `String value
  | `List values -> `List (List.map to_safe values)
  | `Assoc fields -> `Assoc (List.map (fun (key, value) -> (key, to_safe value)) fields)

let rec to_proto_json (json : Yojson.Safe.t) : Ocaml_protoc_plugin.Json.t =
  match json with
  | `Null -> `Null
  | `Bool value -> `Bool value
  | `Int value -> `String (string_of_int value)
  | `Intlit value -> (match int_of_string_opt value with Some n -> `Int n | None -> `String value)
  | `Float value -> `Float value
  | `String value -> `String value
  | `List values -> `List (List.map to_proto_json values)
  | `Assoc fields -> `Assoc (List.map (fun (key, value) -> (key, to_proto_json value)) fields)

let field name json = member name json

let string_opt json = match json with `String value -> Some value | _ -> None

let enum_symbol value =
  let buffer = Buffer.create (String.length value) and underscore = ref false in
  String.iter
    (fun character ->
      if (character >= 'a' && character <= 'z') || (character >= 'A' && character <= 'Z')
         || (character >= '0' && character <= '9') then (
        if !underscore && Buffer.length buffer > 0 then Buffer.add_char buffer '_';
        underscore := false;
        Buffer.add_char buffer (Char.uppercase_ascii character))
      else underscore := true)
    value;
  let symbol = Buffer.contents buffer in
  if symbol = "" || (symbol.[0] >= '0' && symbol.[0] <= '9') then "VALUE_" ^ symbol else symbol

let rec protobuf_value schema value =
  match (field "type" schema, value) with
  | `String "string", `String value when field "enum" schema <> `Null ->
      `String (enum_symbol value)
  | `String "object", `Assoc fields ->
      let properties = field "properties" schema |> to_assoc in
      `Assoc
        (List.map
           (fun (name, value) ->
             match List.assoc_opt name properties with
             | None -> (name, value)
             | Some schema -> (name, protobuf_value schema value))
           fields)
  | `String "array", `List values ->
      let item = field "items" schema in
      `List (List.map (protobuf_value item) values)
  | _ -> value

let int_string json =
  match json with `Int value -> Some (string_of_int value) | `Intlit value -> Some value | _ -> None

let rec normalize_input schema value =
  match (field "type" schema, value) with
  | `String "string", `String symbol when field "enum" schema <> `Null ->
      (match field "enum" schema |> to_list |> List.find_opt (fun value -> enum_symbol (to_string value) = symbol) with
      | Some value -> value
      | None -> value)
  | `String "integer", `String number ->
      (match int_of_string_opt number with Some number -> `Int number | None -> value)
  | `String "object", `Assoc fields ->
      let properties = field "properties" schema |> to_assoc in
      let normalized =
        List.map
          (fun (name, value) ->
            match List.assoc_opt name properties with
            | None -> (name, value)
            | Some schema -> (name, normalize_input schema value))
          fields
      in
      let missing_empty_arrays =
        field "required" schema |> to_list
        |> List.filter_map (function
             | `String name
               when not (List.mem_assoc name normalized)
                    && field "type" (List.assoc name properties) = `String "array" ->
                 Some (name, `List [])
             | _ -> None)
      in
      `Assoc (normalized @ missing_empty_arrays)
  | `String "array", `List values ->
      let item = field "items" schema in
      `List (List.map (normalize_input item) values)
  | _ -> value

let status ?message code = (Grpc.Status.v ?message code, None)

let rpc_status code =
  let status =
    match code with
    | 400 | 422 -> Grpc.Status.Invalid_argument
    | 401 -> Grpc.Status.Unauthenticated
    | 403 -> Grpc.Status.Permission_denied
    | 404 -> Grpc.Status.Not_found
    | 409 -> Grpc.Status.Already_exists
    | 413 -> Grpc.Status.Resource_exhausted
    | 503 -> Grpc.Status.Unavailable
    | _ -> Grpc.Status.Internal
  in
  status

let domain_field code =
  let buffer = Buffer.create (String.length code + 8) in
  String.iteri
    (fun index character ->
      if character >= 'A' && character <= 'Z' then (
        if index > 0 then Buffer.add_char buffer '_';
        Buffer.add_char buffer (Char.lowercase_ascii character))
      else Buffer.add_char buffer character)
    code;
  Buffer.contents buffer

let domain_case body =
  let error = field "error" body in
  let code = field "code" error |> to_string in
  let branch = domain_field code in
  let details = field "details" error in
  let body =
    if details = `Null then `Assoc [ (branch, `Assoc []) ]
    else `Assoc [ (branch, `Assoc [ ("details", details) ]) ]
  in
  body

let protobuf_outcome entries operation json =
  let t = Registry.find entries operation in
  match json with
  | `Assoc [ ("completed", output) ] ->
      `Assoc [ ("completed", protobuf_value t.output output) ]
  | `Assoc [ (case, error) ] ->
      let declared =
        List.find_opt
          (fun error ->
            let code = field "code" (field "properties" error) |> field "const" |> to_string in
            domain_field code = case)
          t.errors
      in
      (match declared with
      | None -> json
      | Some declared ->
          let details = field "details" (field "properties" declared) in
          if details = `Null then json
          else
            `Assoc
              [
                ( case,
                  `Assoc [ ("details", protobuf_value details (field "details" error)) ] );
              ])
  | _ -> json

let outcome_json = function
  | Invoke.Pending receipt ->
      `Assoc
        [
          ( "pending",
            `Assoc
              [
                ("run_id", field "run_id" receipt);
                ("state", field "state" receipt);
              ] );
        ]
  | Invoke.Value result -> `Assoc [ ("completed", result) ]
  | Invoke.Rejected (Some body) -> domain_case body
  | Invoke.Rejected None -> `Assoc [ ("declined", `Assoc [ ("reason", `String "approval") ]) ]
  | Invoke.Failed message -> failwith message
  | Invoke.Items _ -> invalid_arg "gRPC unary cannot return a stream"

let add service ~rpc_name ~operation ~request_of_proto ~request_to_json ~response_of_json
    ~response_to_proto actor entries visible =
  let json_options = Ocaml_protoc_plugin.Json_options.make ~json_names:false () in
  let handle bytes =
    if not (List.exists (fun t -> t.Operation.name = operation) visible) then
      Lwt.return (status ~message:"Forbidden" Grpc.Status.Permission_denied)
    else match request_of_proto (Ocaml_protoc_plugin.Reader.create bytes) with
    | Error _ -> Lwt.return (status ~message:"Invalid protobuf request" Grpc.Status.Invalid_argument)
    | Ok request ->
        let request_json = request_to_json json_options request |> to_safe in
        let call =
          match request_json with
          | `Assoc [ ("submit", submit) ] ->
              let input_schema = (Registry.find entries operation).input in
              let args = normalize_input input_schema (field "input" submit) in
              let key = string_opt (field "idempotency_key" submit) in
              let at = int_string (field "run_at" submit) in
              Lwt.map (Result.map (fun result -> result))
                (Invoke.call actor entries operation args key at)
          | `Assoc [ ("resume", resume) ] ->
              (match string_opt (field "run_id" resume) with
              | Some id -> Lwt.map Result.ok (Invoke.resume actor entries operation id)
              | None -> Lwt.return (Error (Domain.Invalid "Missing run ID")))
          | _ -> Lwt.return (Error (Domain.Invalid "Missing request action"))
        in
        let* result =
          Lwt.catch
            (fun () ->
              Lwt.map (fun result -> `Result result)
                (Lwt_unix.with_timeout Limits.deadline (fun () ->
                     Limits.within Limits.requests (fun () -> call))))
            (function
              | Remote.Rpc code -> Lwt.return (`Exception (rpc_status code, "RPC rejected"))
              | Limits.Busy -> Lwt.return (`Exception (Grpc.Status.Resource_exhausted, "Server busy"))
              | Lwt_unix.Timeout ->
                  Lwt.return (`Exception (Grpc.Status.Deadline_exceeded, "Request deadline exceeded"))
              | _ -> Lwt.return (`Exception (Grpc.Status.Internal, "Execution failed")))
        in
        let json =
          match result with
          | `Exception (code, message) -> Lwt.return (Error (`Status (code, message)))
          | `Result (Error (Domain.Invalid message)) ->
              Lwt.return (Error (`Invalid message))
          | `Result (Error (Domain.Rejected body)) ->
              Lwt.return (Ok (domain_case (`Assoc [ ("error", body) ])))
          | `Result (Ok (Invoke.Failed message)) -> Lwt.return (Error (`Unavailable message))
          | `Result (Ok outcome) -> Lwt.return (Ok (outcome_json outcome))
        in
        let+ json = json in
        (match json with
        | Error (`Invalid message) -> status ~message Grpc.Status.Invalid_argument
        | Error (`Unavailable message) -> status ~message Grpc.Status.Unavailable
        | Error (`Status (code, message)) -> status ~message code
        | Ok json ->
            (match response_of_json (to_proto_json (protobuf_outcome entries operation json)) with
            | Error _ -> status ~message:"Invalid generated response" Grpc.Status.Internal
            | Ok response ->
                let writer = response_to_proto response in
                (Grpc.Status.v Grpc.Status.OK, Some (Ocaml_protoc_plugin.Writer.contents writer))))
  in
  Grpc_lwt.Server.Service.add_rpc ~name:rpc_name
    ~rpc:(Grpc_lwt.Server.Rpc.Unary handle) service
