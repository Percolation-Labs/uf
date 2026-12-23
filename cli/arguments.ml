open Common

let commands =
  [
    "preview"; "submit"; "topics"; "subscriptions"; "retry"; "skip";
    "init";
    "run";
    "call";
    "worker"; "queue-stats"; "observe";
    "agent";
    "check";
    "approve";
    "reject";
    "status";
    "key";
    "setup";
    "doctor";
    "lock";
    "build";
    "bundle";
    "diff";
    "dev";
    "serve";
    "exec";
    "recollect";
    "token";
  ]

let help args = List.exists (fun arg -> arg = "-h" || arg = "--help") args
let catalog () = if Sys.file_exists ".uf/functions.json" then entries () else []

let listing nested =
  let all = catalog () in
  let ids = List.map (lookup "name") all in
  let names =
    if nested then ids else commands @ List.filter (fun n -> not (List.mem n commands)) ids
  in
  Printf.printf "usage: uf %s{%s} [options]\n"
    (if nested then "run " else "")
    (String.concat "," names);
  if not nested then
    print_endline "Build and call typed OCaml functions. Use uf run FUNCTION --help for its flags.";
  List.iter
    (fun e ->
      let n = lookup "name" e in
      let cmd = if nested || List.mem n commands then "uf run " ^ n else "uf " ^ n in
      Printf.printf "  %-24s %s\n" cmd (lookup "description" e))
    all

let usage cmd =
  let suffix =
    match cmd with
    | "submit" -> "--topic TOPIC --idempotency-key KEY [--input JSON]"
    | "topics" -> ""
    | "subscriptions" -> "[activate --subject ID | retire NAME]"
    | "retry" | "skip" -> "RUN_ID"
    | "preview" -> "PIPELINE [--input JSON] (or JSON on stdin; local, no persistence)"
    | "init" -> "[--bank | --platform | --events | --pipelines | --workflows | --orders | --conversations | --webhooks] DIRECTORY"
    | "build" -> "[--offline]"
    | "doctor" -> "[--port PORT] [--postgrest URL]"
    | "bundle" -> "--node FILE NAME"
    | "serve" -> "[--port PORT] [--consumers 0..32] [--queue NAME]"
    | "exec" -> "[--serve] [--port PORT] -- COMMAND [ARGS...]"
    | "recollect" -> "apply <FILE | -> | graph TYPE KEY [--direction out|in|both] [--depth N] [--valid-at MS] [--known-at LSN]"
    | "dev" -> "[--port PORT]"
    | "token" -> "[SUBJECT] [--scopes SCOPES]"
    | "worker" | "observe" -> "[--once] [--queue NAME]"
    | "queue-stats" -> "[--queue NAME]"
    | "diff" -> "BASELINE.json"
    | "call" -> "FUNCTION [--key KEY] [--at TIME] < input.json"
    | "status" | "approve" | "reject" -> "RUN_ID"
    | _ -> ""
  in
  Printf.printf "usage: uf %s %s\n" cmd suffix

let split arg =
  match String.index_opt arg '=' with
  | None -> (arg, None)
  | Some i -> (String.sub arg 0 i, Some (String.sub arg (i + 1) (String.length arg - i - 1)))

let parse options args =
  let rec loop fields positional = function
    | [] -> (fields, List.rev positional)
    | "--" :: rest -> (fields, List.rev_append positional rest)
    | arg :: rest when String.starts_with ~prefix:"--" arg ->
        let flag, value = split arg in
        let key =
          match List.assoc_opt flag options with
          | Some k -> k
          | None -> fail "Unknown argument %s" flag
        in
        if List.mem_assoc key fields then fail "duplicate argument %s" flag;
        let value, rest =
          match (value, rest) with
          | Some s, _ -> (s, rest)
          | None, s :: xs when not (String.starts_with ~prefix:"--" s) -> (s, xs)
          | _ -> fail "Expected a value for %s" flag
        in
        loop ((key, value) :: fields) positional rest
    | arg :: rest -> loop fields (arg :: positional) rest
  in
  loop [] [] args

let simple flags args = parse (List.map (fun k -> (k, k)) flags) args
let no_extra = function [] -> () | arg :: _ -> fail "Unexpected argument %s" arg

let require key fields =
  match List.assoc_opt key fields with Some v -> v | None -> fail "Missing %s" key

let convert schema value =
  if has "enum" schema && not (List.mem value (member "enum" schema |> strings)) then
    fail "invalid choice %s" value;
  match lookup "type" schema with
  | "integer" -> (
      match int_of_string_opt value with
      | None -> fail "invalid int value: %s" value
      | Some n -> `Int n)
  | "string" -> `String value
  | "number" ->
      let n = float_of_string value in
      if Float.is_finite n then `Float n else failwith "Expected finite number"
  | "boolean" -> `Bool (bool_of_string value)
  | "object" | "array" -> Json.from_string value
  | kind -> fail "Unsupported flag type %s" kind

let controls entry =
  if has "topic" entry then ["--key"] else
  match lookup "execution" entry with
  | "scheduled" -> [ "--key"; "--at" ]
  | "workflow" | "durable" -> [ "--key" ]
  | _ -> []

let field_flags controls name =
  let plain = "--" ^ name in
  if plain = "--help" || List.mem plain controls then [ "--field." ^ name ]
  else List.sort_uniq compare [ replace "_" "-" plain; plain ]

let describe entry fields controls =
  Printf.printf "uf run %s\n%s\n" (lookup "name" entry) (lookup "description" entry);
  List.iter
    (fun flag -> Printf.printf "  %s %s\n" flag (if flag = "--key" then "KEY" else "UNIX_SECONDS"))
    controls;
  List.iter
    (fun (flags, _, schema, required) ->
      let enum =
        if has "enum" schema then " · " ^ String.concat " | " (strings (member "enum" schema))
        else ""
      in
      Printf.printf "  %s %s%s%s\n" (String.concat ", " flags)
        (String.uppercase_ascii (lookup "type" schema))
        (if required then "" else " (optional)")
        enum)
    fields;
  if has "resources" entry then
    Printf.printf "Resources %s\n" (Json.to_string (member "resources" entry));
  Printf.printf "%s · %s · requires UF_TOKEN with all scopes %s\n" (lookup "group" entry)
    (lookup "execution" entry) (lookup "scope" entry)

let operation name args =
  let entry =
    match List.find_opt (fun e -> lookup "name" e = name) (catalog ()) with
    | Some e -> e
    | None -> fail "invalid choice %s. Run uf build and uf run --help" name
  in
  let input = member "input" entry and controls = controls entry in
  let required = member "required" input |> strings in
  let fields =
    member "properties" input |> to_assoc
    |> List.map (fun (k, v) -> (field_flags controls k, k, v, List.mem k required))
  in
  if help args then (
    describe entry fields controls;
    exit 0);
  let options =
    List.concat_map (fun (flags, k, _, _) -> List.map (fun flag -> (flag, k)) flags) fields
  in
  let values, extra = parse (options @ List.map (fun flag -> (flag, flag)) controls) args in
  no_extra extra;
  List.iter (fun flag -> ignore (require flag values)) controls;
  let fields =
    List.filter_map
      (fun (flags, k, v, required) ->
        match List.assoc_opt k values with
        | Some raw -> Some (k, convert v raw)
        | None when required -> fail "Missing %s" (List.hd flags)
        | None -> None)
      fields
  in
  (values, Json.to_string (`Assoc fields))
