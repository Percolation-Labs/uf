open Common
open Printf

let schema ~offline ~update config base mounts =
  if not (matches "http://127[.]0[.]0[.]1:[0-9]+" base) then
    failwith "Only loopback PostgREST mounts are supported";
  let lock = "uf.lock" in
  if mounts = [] then `Assoc []
  else (
    if not offline then (
      let token = if has "auth" config then Config.bearer () else Config.token "sam" "" in
      let schema_raw =
        try request token (base ^ "/")
        with
        | Unix.Unix_error _ | Lwt_unix.Timeout | Cohttp_lwt.Connection.Retry | End_of_file ->
            fail
              "cannot reach PostgREST at %s. Start the database services with `docker compose up \
               -d --wait` (or check `uf doctor --postgrest %s`)."
              base base
        | Failure msg
          when matches "Expected HTTP 200, got 50[234]" msg ->
            fail
              "%s: cannot reach PostgREST at %s. Start the database services with `docker compose \
               up -d --wait` (or check `uf doctor --postgrest %s`)."
              msg base base
      in
      let paths = schema_raw |> Json.from_string |> member "paths" in
      let select (n, _) =
        let desc = member ("/rpc/" ^ ident n) paths |> member "post" in
        if desc = `Null then fail "Missing RPC %s" n;
        (n, desc)
      in
      let snapshot = `Assoc [ ("config", config); ("rpc", `Assoc (List.map select mounts)) ] in
      if update then save lock snapshot;
      if not (Sys.file_exists lock && Json.equal (json lock) snapshot) then
        failwith "Contract drift. Review the RPC, run uf lock and inspect git diff.");
    let data = json lock in
    if not (Json.equal (member "config" data) config) then failwith "uf.json differs from uf.lock";
    member "rpc" data)

let register buf rpc (name, settings) =
  let n = ident name and desc = member name rpc in
  let body =
    match
      member "parameters" desc |> to_list |> List.filter (fun p -> member "in" p = `String "body")
    with
    | [ p ] -> member "schema" p
    | _ -> fail "Expected one RPC body for %s" n
  in
  let output =
    member "output" settings |> to_assoc |> List.map (fun (k, v) -> (k, `Assoc [ ("type", v) ]))
  in
  let out =
    `Assoc
      [
        ("type", `String "object");
        ("properties", `Assoc output);
        ("required", `List (List.map (fun (k, _) -> `String k) output));
      ]
  in
  List.iter
    (fun (suffix, obj) ->
      let fields = member "properties" obj in
      if
        names fields = []
        || List.sort compare (names fields) <> List.sort compare (member "required" obj |> strings)
      then failwith "Expected required RPC arguments";
      List.iter
        (fun (_, v) ->
          if not (List.mem (lookup "type" v) [ "integer"; "string" ]) then
            failwith "Expected string/integer fields")
        (to_assoc fields);
      ignore (Client.define ~mounted:true buf (n ^ suffix) obj))
    [ ("_input", body); ("_output", out) ];
  bprintf buf
    {|let %s token q =
  let open Lwt.Syntax in
  let+ raw = Remote.call base token %S (%s_input_to_yojson q) in
  match %s_output_of_yojson raw with Ok x -> Ok x | Error _ -> raise (Remote.Rpc 502)
|}
    n n n n;
  sprintf
    {|Operation.make ~policy:(Policy.apply Functions.uf_default None Policy.default) ~source:Operation.Postgres ~scope:%S
 ~group:%S ~name:%S ~description:%S
 ~input:(Ppx_deriving_jsonschema_runtime.json_schema %s_input_jsonschema)
 ~output:(Ppx_deriving_jsonschema_runtime.json_schema %s_output_jsonschema)
 %s_input_of_yojson %s_output_to_yojson (Operation.map_error (fun s -> Domain.Invalid s) (%s token))|}
    (lookup "scope" settings)
    (default "group" "General" settings)
    (ident (default "operation_id" n settings))
    (default "summary" n desc) n n n n n

let generate ~offline ~update config =
  if not (has "postgrest" config) then (
    if has "mount" config || member "durable" config = `Bool true then
      failwith "uf.json: mount and durable storage require postgrest";
    "let base = \"\"\nlet functions _ = []\n")
  else
    let base = lookup "postgrest" config and mounts = member "mount" config |> to_assoc in
    let rpc = schema ~offline ~update config base mounts in
    let buf = Buffer.create 1024 in
    bprintf buf "let base = %S\n" base;
    let regs = List.map (register buf rpc) mounts in
    if regs = [] then Buffer.add_string buf "let functions _ = []\n"
    else bprintf buf "let functions token = [%s]\n" (String.concat ";\n" regs);
    Buffer.contents buf
