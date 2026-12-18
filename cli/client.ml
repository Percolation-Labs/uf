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

let operation buf entry =
  let n = ident (lookup "name" entry) and mode = lookup "execution" entry in
  if n = "mcp" then failwith "mcp is a reserved route";
  List.iter
    (fun kind ->
      let schema = member kind entry in
      if member "type" schema <> `String "object" then
        failwith "Operations require input and output records";
      ignore (define buf (n ^ "_" ^ kind) schema))
    [ "input"; "output" ];
  let cases = member "errors" entry |> to_list in
  if cases <> [] then (
    if mode <> "immediate" then
      failwith "Typed business errors currently require immediate execution";
    errors buf n cases);
  match mode with
  | "stream" ->
      bprintf buf
        "let %s ~stream q =\n  stream \"/%s\" (%s_input_to_yojson q) %s_output_of_yojson\n" n n n n
  | "immediate" ->
      let result =
        if cases = [] then n ^ "_output_of_yojson raw"
        else "let status,body = raw in " ^ n ^ "_decode status body"
      in
      bprintf buf
        {|let %s ~post q =
  let open Lwt.Syntax in
  let+ raw = post "/%s" (%s_input_to_yojson q) in
  %s
|}
        n n n result
  | _ ->
      let at = if mode = "scheduled" then "~at " else "" in
      bprintf buf
        {|let %s ~submit ~key %sq =
  let open Lwt.Syntax in
  let+ raw=submit ~key %s"/%s" (%s_input_to_yojson q) in
  uf_receipt_of_yojson raw
|}
        n at at n n

let generate entries =
  let buf = Buffer.create 2048 in
  if List.exists deferred entries then
    Buffer.add_string buf
      "type uf_receipt = { run_id : string; state : string } [@@deriving yojson]\n";
  List.iter (operation buf) entries;
  Buffer.contents buf
