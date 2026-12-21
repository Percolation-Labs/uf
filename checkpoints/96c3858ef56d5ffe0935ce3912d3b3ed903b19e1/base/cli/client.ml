open Common
open Printf

let constructor s = if matches "[A-Z][a-zA-Z0-9_]*" s then s else fail "Invalid variant constructor"

let rec define ?(mounted = false) buf name schema =
  match member "type" schema with
  | `String "string" when has "enum" schema ->
      let cases = member "enum" schema |> strings |> List.map constructor |> String.concat " | " in
      bprintf buf
        {|type %s = %s [@@deriving yojson]
let %s_to_yojson x = match %s_to_yojson x with
  | `List [tag] -> tag | _ -> invalid_arg "Invalid enum"
let %s_of_yojson x = %s_of_yojson (`List [x])
|}
        name cases name name name name;
      name
  | `String "integer" -> "int"
  | `String "number" -> "float"
  | `String "boolean" -> "bool"
  | `String "string" -> "string"
  | `String "array" -> define buf (name ^ "_item") (member "items" schema) ^ " list"
  | `String "object" ->
      let required = member "required" schema |> strings in
      let fields =
        member "properties" schema |> to_assoc
        |> List.map (fun (k, prop) ->
            let ty = define buf (name ^ "_" ^ ident k) prop in
            k ^ " : " ^ ty ^ if List.mem k required then "" else " option [@default None]")
      in
      bprintf buf "type %s = { %s } [@@deriving yojson%s]\n" name (String.concat "; " fields)
        (if mounted then ", jsonschema" else "");
      name
  | _ -> fail "Unsupported contract at %s" name

let errors buf name cases =
  let tags =
    List.mapi
      (fun i case ->
        let fields = member "properties" case in
        let tag = member "code" fields |> lookup "const" |> constructor in
        if has "details" fields then
          tag ^ " of " ^ define buf (sprintf "%s_detail_%d" name i) (member "details" fields)
        else tag)
      cases
  in
  bprintf buf
    {|type %s_error = %s [@@deriving yojson]
let %s_decode status raw =
  match status,raw with
  | 200,value -> Result.map_error (fun msg -> `Decode msg) (%s_output_of_yojson value)
  | 422,`Assoc [("error",`Assoc fields)] ->
      let args = match List.assoc_opt "details" fields with Some x -> [x] | None -> [] in
      (match List.assoc_opt "code" fields with
       | Some code -> (match %s_error_of_yojson (`List (code :: args)) with
         | Ok err -> Error (`Domain err) | Error msg -> Error (`Decode msg))
       | None -> Error (`Decode "Missing error code"))
  | code,_ -> Error (`Http (code,raw))
|}
    name (String.concat " | " tags) name name name

let deferred entry = not (List.mem (lookup "execution" entry) [ "immediate"; "stream" ])

let deferred_types buf name cases =
  let cap = String.capitalize_ascii name in
  if cases = [] then bprintf buf "type %s_error = string [@@deriving yojson]\n" name;
  bprintf buf "type %s_run = { run_id : string }\n" name;
  bprintf buf
    "type %s_invocation = %s_submit of { input : %s_input; key : string; at : int option } | %s_resume of %s_run\n"
    name cap name cap name;
  bprintf buf
    "type %s_outcome = %s_pending of %s_run * string | %s_completed of %s_output | %s_domain_error of %s_error | %s_declined | %s_failed of string | %s_transport_error of int * Yojson.Safe.t\n"
    name cap name cap name cap name cap cap cap;
  bprintf buf "let %s_decode_domain_error body = match Yojson.Safe.Util.member \"error\" body with\n" name;
  if cases = [] then Buffer.add_string buf "| `String message -> Ok message | _ -> Error \"Invalid domain error\"\n"
  else (
    Buffer.add_string buf
      "| `Assoc fields -> (match List.assoc_opt \"code\" fields with | Some code -> let args = match List.assoc_opt \"details\" fields with Some x -> [x] | None -> [] in (match ";
    bprintf buf "%s_error_of_yojson (`List (code :: args)) with | Ok error -> Ok error | Error message -> Error message) | None -> Error \"Missing error code\")\n| _ -> Error \"Invalid domain error\"\n" name);
  bprintf buf
    {|let %s_parse response =
  match response.status with
  | 202 ->
      (match response.location with
       | Some location ->
           (match String.index_opt location '=' with
            | Some i -> Ok (%s_pending ({ run_id = String.sub location (i + 1) (String.length location - i - 1) }, "queued"))
            | None -> Error "Missing run ID in Location")
       | None -> Error "Missing Location header")
  | 200 -> Result.map (fun value -> %s_completed value) (%s_output_of_yojson response.body)
  | 422 -> Result.map (fun value -> %s_domain_error value) (%s_decode_domain_error response.body)
  | 409 when Yojson.Safe.Util.member "code" response.body = `String "approval_declined" -> Ok %s_declined
  | 503 when Yojson.Safe.Util.member "code" response.body = `String "run_failed" ->
      let message = match Yojson.Safe.Util.member "error" response.body with `String s -> s | _ -> "Run failed" in
      Ok (%s_failed message)
  | code -> Ok (%s_transport_error (code, response.body))
let %s ~submit ~resume = function
  | %s_submit { input; key; at } ->
      let open Lwt.Syntax in
      let+ response = submit ~key ~at ~path:"/%s" (%s_input_to_yojson input) in
      %s_parse response
  | %s_resume run ->
      let open Lwt.Syntax in
      let+ response = resume ~path:("/%s?run_id=" ^ run.run_id) in
      %s_parse response
|}
    name cap cap name cap name cap cap cap name cap name name name cap name name

let operation buf entry =
  let name = ident (lookup "name" entry) and mode = lookup "execution" entry in
  let cases = member "errors" entry |> to_list in
  List.iter
    (fun kind ->
      let schema = member kind entry in
      if member "type" schema <> `String "object" then
        fail "Operations require record contracts";
      ignore (define buf (name ^ "_" ^ kind) schema))
    [ "input"; "output" ];
  if cases <> [] then errors buf name cases;
  if deferred entry then deferred_types buf name cases;
  match mode with
  | "stream" ->
      bprintf buf "let %s ~stream q = stream \"/%s\" (%s_input_to_yojson q) %s_output_of_yojson\n" name name name name
  | "immediate" when has "topic" entry ->
      bprintf buf "let %s ~post ~key q = let open Lwt.Syntax in let+ raw = post ~key \"/%s\" (%s_input_to_yojson q) in %s_output_of_yojson raw\n" name name name name
  | "immediate" ->
      let result = if cases = [] then name ^ "_output_of_yojson raw" else "let status,body = raw in " ^ name ^ "_decode status body" in
      bprintf buf "let %s ~post q = let open Lwt.Syntax in let+ raw = post \"/%s\" (%s_input_to_yojson q) in %s\n" name name name result
  | _ -> ()

let generate entries =
  let entries = List.filter (supports "http") entries in
  let buf = Buffer.create 2048 in
  if List.exists deferred entries then
    Buffer.add_string buf "type uf_http_response = { status : int; body : Yojson.Safe.t; location : string option }\n";
  List.iter (operation buf) entries;
  Buffer.contents buf
