open Common

let cap s = String.capitalize_ascii s

let snake s =
  let b = Buffer.create (String.length s + 8) in
  String.iteri
    (fun i c ->
      if c >= 'A' && c <= 'Z' then (
        if i > 0 then Buffer.add_char b '_';
        Buffer.add_char b (Char.lowercase_ascii c))
      else Buffer.add_char b c)
    s;
  Buffer.contents b

let proto_ident s =
  let s = snake s in
  if matches "[a-z][a-z0-9_]*" s then s else fail "Unsupported protobuf identifier %S" s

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

let string_field schema name =
  match member name schema with `String s -> s | _ -> ""

let list_field schema name = match member name schema with `List xs -> xs | _ -> []

let assoc_field schema name = match member name schema with `Assoc xs -> xs | _ -> []

let rec message lock buf scope name schema =
  let props = assoc_field schema "properties" in
  Buffer.add_string buf ("message " ^ name ^ " {\n");
  let definitions = List.map (fun (field, schema) ->
      let repeated, ty = type_of_schema lock buf scope (name ^ cap field) schema in
      (proto_ident field, (if repeated then "repeated " else "optional ") ^ ty)) props in
  let fields, removed = Proto_lock.fields lock scope ~first:1 definitions in
  Proto_lock.reserve buf removed;
  List.iter (fun (f : Proto_lock.field) ->
      Printf.bprintf buf "  %s %s = %d;\n" f.kind f.name f.number) fields;
  Buffer.add_string buf "}\n\n"

and type_of_schema lock buf scope nested schema =
  let ty = string_field schema "type" in
  match ty with
  | "object" ->
      message lock buf (scope ^ "." ^ nested) nested schema;
      (false, nested)
  | "array" ->
      let repeated, item = type_of_schema lock buf scope (nested ^ "Item") (member "items" schema) in
      if repeated then fail "Nested arrays are unsupported at %s.%s" scope nested;
      (true, item)
  | "integer" -> (false, "int64")
  | "number" -> (false, "double")
  | "boolean" -> (false, "bool")
  | "string" when member "enum" schema <> `Null ->
      let values = list_field schema "enum" |> List.map to_string in
      let symbols = List.map enum_symbol values in
      if List.length symbols <> List.length (List.sort_uniq String.compare symbols) then
        fail "Enum values collide in protobuf contract %s" nested;
      let enum_name = nested ^ "Enum" in
      Buffer.add_string buf ("enum " ^ enum_name ^ " {\n");
      let fields, removed = Proto_lock.fields lock (scope ^ "." ^ enum_name) ~first:0
          (List.map (fun symbol -> (symbol, "enum")) symbols) in
      Proto_lock.reserve buf removed;
      List.iter (fun (f : Proto_lock.field) ->
          Printf.bprintf buf "  %s = %d;\n" f.name f.number) fields;
      Buffer.add_string buf "}\n";
      (false, enum_name)
  | "string" -> (false, "string")
  | _ -> fail "Unsupported protobuf schema at %s.%s" scope nested

let error_messages lock buf entry response_fields =
  let name = cap (lookup "name" entry) in
  let errors = list_field entry "errors" in
  List.iteri
    (fun i error ->
      let code = member "properties" error |> member "code" |> member "const" |> to_string in
      let tag = proto_ident code in
      let msg = name ^ cap code in
      let details = member "details" (member "properties" error) in
      Buffer.add_string buf ("message " ^ msg ^ " {\n");
      let definitions = match details with
        | `Null -> []
        | schema ->
            let repeated, ty = type_of_schema lock buf msg (msg ^ "Details") schema in
            [ ("details", (if repeated then "repeated " else "optional ") ^ ty) ] in
      let fields, removed = Proto_lock.fields lock msg ~first:1 definitions in
      Proto_lock.reserve buf removed;
      List.iter (fun (f : Proto_lock.field) ->
          Printf.bprintf buf "  %s %s = %d;\n" f.kind f.name f.number) fields;
      Buffer.add_string buf "}\n\n";
      response_fields := !response_fields @ [ (tag, msg, i + 4) ])
    errors

let operation lock buf service entry =
  let name = lookup "name" entry in
  let cap_name = cap name in
  let input = member "input" entry and output = member "output" entry in
  if string_field input "type" <> "object" || string_field output "type" <> "object" then
    fail "gRPC requires record contracts for %s" name;
  message lock buf (cap_name ^ "Input") (cap_name ^ "Input") input;
  message lock buf (cap_name ^ "Output") (cap_name ^ "Output") output;
  Buffer.add_string buf
    (Printf.sprintf
       "message Submit%s { %sInput input = 1; optional string idempotency_key = 2; optional int64 run_at = 3; }\n"
       cap_name cap_name);
  Buffer.add_string buf
    (Printf.sprintf "message Resume%s { string run_id = 1; }\n" cap_name);
  Buffer.add_string buf
    (Printf.sprintf
       "message %sRequest { oneof action { Submit%s submit = 1; Resume%s resume = 2; } }\n"
       cap_name cap_name cap_name);
  let fields = ref [ ("pending", "Pending", 1); ("completed", cap_name ^ "Output", 2); ("declined", "Declined", 3) ] in
  error_messages lock buf entry fields;
  let fields, removed = Proto_lock.fields lock (cap_name ^ "Response") ~first:1
      (List.map (fun (name, ty, _) -> (name, ty)) !fields) in
  Buffer.add_string buf (Printf.sprintf "message %sResponse {\n" cap_name);
  Proto_lock.reserve buf removed;
  Buffer.add_string buf "oneof outcome {\n";
  List.iter (fun (f : Proto_lock.field) ->
      Printf.bprintf buf "  %s %s = %d;\n" f.kind f.name f.number) fields;
  Buffer.add_string buf "} }\n";
  Buffer.add_string service
    (Printf.sprintf "rpc %s (%sRequest) returns (%sResponse);\n" cap_name cap_name cap_name)

let generate lock entries =
  let buf = Buffer.create 8192 and service = Buffer.create 2048 in
  Buffer.add_string buf "syntax = \"proto3\";\npackage uf.v1;\n\n";
  Buffer.add_string buf
    "message Pending { string run_id = 1; string state = 2; }\nmessage Declined { string reason = 1; }\n\n";
  List.iter
    (fun entry -> if supports "grpc" entry then operation lock buf service entry)
    entries;
  List.iter (fun entry ->
      if not (supports "grpc" entry) then
        let name = cap (lookup "name" entry) in
        Proto_lock.retain lock [ name ^ "Input"; name ^ "Output"; name ^ "Response" ]) entries;
  Buffer.add_string buf "service Functions {\n";
  Buffer.add_buffer buf service;
  Buffer.add_string buf "}\n";
  Buffer.contents buf

let generate_dispatch entries =
  let buf = Buffer.create 4096 in
  Buffer.add_string buf
    "let make_service _actor _entries _visible =\n  let service = Grpc_lwt.Server.Service.v () in\n";
  List.iter
    (fun entry ->
      if supports "grpc" entry then (
        let name = lookup "name" entry in
        let module_name = cap name in
        Printf.bprintf buf
          "  let service = Grpc_dispatch.add service ~rpc_name:%S ~operation:%S ~request_of_proto:Uf.Uf.V1.%sRequest.from_proto ~request_to_json:Uf.Uf.V1.%sRequest.to_json ~response_of_json:Uf.Uf.V1.%sResponse.from_json ~response_to_proto:Uf.Uf.V1.%sResponse.to_proto _actor _entries _visible in\n"
          module_name name module_name module_name module_name module_name;
        ()))
    entries;
  Buffer.add_string buf "  service\n";
  Buffer.contents buf
