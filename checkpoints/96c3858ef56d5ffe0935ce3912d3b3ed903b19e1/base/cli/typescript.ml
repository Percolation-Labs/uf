open Common

let rec shape path schema =
  let array key = member key schema |> to_list in
  match lookup "type" schema with
  | "object" ->
      let required = member "required" schema |> strings in
      member "properties" schema |> to_assoc
      |> List.map (fun (name, schema) ->
             Printf.sprintf "%S%s: %s" name (if List.mem name required then "" else "?")
               (shape (path ^ "." ^ name) schema))
      |> String.concat "; " |> fun fields -> "{ " ^ fields ^ " }"
  | "array" -> "Array<" ^ shape (path ^ "[]") (member "items" schema) ^ ">"
  | "integer" | "number" -> "number"
  | "boolean" -> "boolean"
  | "string" when has "enum" schema -> array "enum" |> List.map Json.to_string |> String.concat " | "
  | "string" -> "string"
  | _ -> fail "Unsupported TypeScript contract at %s" path

let errors entry =
  match member "errors" entry |> to_list with
  | [] -> "string"
  | errors ->
      "string | " ^ (List.map (fun error ->
          let props = member "properties" error in
          let code = member "const" (member "code" props) |> Json.to_string in
          let details = match member "details" props with
            | `Null -> ""
            | schema -> "; details: " ^ shape (lookup "name" entry ^ ".error") schema in
          "{ code: " ^ code ^ details ^ " }") errors |> String.concat " | ")

let generate entries =
  let entries = List.filter (supports "http") entries in
  let buf = Buffer.create 8192 in
  Buffer.add_string buf (read (runtime / "client.ts"));
  let entries = List.filter (fun e -> lookup "execution" e <> "stream") entries in
  List.iter (fun entry ->
      let name = ident (lookup "name" entry) in
      List.iter (fun kind -> Printf.bprintf buf "\nexport type %s_%s = %s;\n"
          name kind (shape (name ^ "." ^ kind) (member kind entry))) ["input"; "output"];
      Printf.bprintf buf "export type %s_error = %s;\n" name (errors entry)) entries;
  Buffer.add_string buf "\nexport function createClient(options: ClientOptions) {\n  const request = transport(options);\n  return {\n";
  List.iter (fun entry ->
      let name = ident (lookup "name" entry) in
      let input = if has "topic" entry then
          "{ submit: " ^ name ^ "_input; key: string; signal?: AbortSignal }"
        else if lookup "execution" entry = "scheduled" then
          "Invocation<" ^ name ^ "_input> & ({ resume: string } | { at: number })"
        else if Client.deferred entry then "Invocation<" ^ name ^ "_input>"
        else "{ input: " ^ name ^ "_input; signal?: AbortSignal }" in
      Printf.bprintf buf "    %S: (call: %s) => request<%s_output, %s_error>(%S, call),\n"
        name input name name name) entries;
  Buffer.add_string buf "  };\n}\n";
  Buffer.contents buf
