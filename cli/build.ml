open Common

let app = ".uf/app"
let source name = Filename.check_suffix name ".ml" || Filename.check_suffix name ".mli"

let files () =
  Sys.readdir runtime |> Array.to_list
  |> List.filter (fun name ->
      source name
      || List.mem name [ "dune"; "dune-project"; "discovery.proto"; "docs.html"; "uf.opam"; ".ocamlformat" ])
  |> List.sort compare

let fingerprint code policies =
  let module Hash = Digestif.SHA256 in
  let sources =
    "functions.ml"
    :: List.filter_map (fun f -> if source f then Some (runtime / f) else None) (files ())
  in
  List.fold_left
    (fun h path -> Hash.feed_string h (Filename.basename path ^ "\000" ^ read path ^ "\000"))
    (Hash.feed_string Hash.empty (code ^ policies))
    sources
  |> Hash.get |> Hash.to_hex

let prepare config mounted =
  let oidc = Config.identity config in
  let libs = Config.libraries config in
  List.iter (fun dir -> if not (Sys.file_exists dir) then Unix.mkdir dir 0o700) [ ".uf"; app ];
  List.iter (fun name -> write (app / name) (read (runtime / name))) (files ());
  if libs <> [] then (
    let dune = read (app / "dune") in
    let extra = String.concat "\n  " libs in
    write (app / "dune")
      (replace "  ppx_deriving_yojson.runtime)"
         ("  ppx_deriving_yojson.runtime\n  " ^ extra ^ ")")
         dune));
  let docs = read (app / "docs.html") in
  let docs =
    if oidc = "None" then docs
    else
      replace "Run <code>uf token</code> in your project directory. Paste the one-hour token below."
        "Paste an access token from your configured identity provider." docs
  in
  let samples = if Sys.file_exists "requests.json" then json "requests.json" else `Assoc [] in
  let policies = if Sys.file_exists "policies.ml" then read "policies.ml" else "" in
  write (app / "policies.ml") policies;
  let page =
    Printf.sprintf
      {|let oidc : (string * string * string) option = %s
let anonymous_discovery = %s
let durable = %b
let build = %S
let html = {ufpage|%s|ufpage}
let samples = Yojson.Safe.from_string %S
|}
      oidc
      ("[" ^ String.concat ";" (List.map (Printf.sprintf "%S") (Config.anonymous_discovery config)) ^ "]")
      (member "durable" config = `Bool true)
      (fingerprint (mounted ^ String.concat "," libs) policies)
      docs (Json.to_string samples)
  in
  write (app / "page.ml") page;
  write (app / "mounted.ml") mounted;
  write (app / "functions.ml") (read "functions.ml");
  write (app / "frozen.ml") "let expected = None\n";
  write (app / "client.ml") "";
  write (app / "grpc_generated.ml")
    "let make_service _actor _entries _visible = Grpc_lwt.Server.Service.v ()\n";
  (docs, names samples)

let build offline =
  let config = Config.project () in
  ignore (Config.identity config);
  let mounted = Mount.generate ~offline ~update:false config in
  let docs, samples = prepare config mounted in
  let compile () =
    run ~label:"build" [ "opam"; "exec"; "--"; "dune"; "build"; "--root"; app; "main.exe" ]
  in
  compile ();
  let binary = app / "_build/default/main.exe" in
  let catalog, api, tools, policies =
    match capture ~propagate:true [ binary; "build" ] |> String.split_on_char '\n' with
    | [ a; b; c; p; "" ] -> (Json.from_string a, b, Json.from_string c, p)
    | _ -> failwith "Invalid build metadata"
  in
  let entries = to_list catalog in
  let ids = List.map (lookup "name") entries in
  if List.exists (fun n -> not (List.mem n ids)) samples then
    failwith "Unknown operation ID in requests.json";
  let client = Client.generate entries in
  let typescript = Typescript.generate entries in
  let proto_lock = Proto_lock.load () in
  let grpc_proto = Grpc.generate proto_lock entries in
  write ".uf/uf.proto" grpc_proto;
  write (app / "uf.proto") grpc_proto;
  write (app / "grpc_generated.ml") (Grpc.generate_dispatch entries);
  run ~label:"protoc"
    [
      "opam";
      "exec";
      "--";
      "protoc";
      "--proto_path=" ^ app;
      "--ocaml_out=" ^ app;
      app / "uf.proto";
    ];
  write (app / "frozen.ml") (Printf.sprintf "let expected = Some %S\n" policies);
  write (app / "client.ml") client;
  compile ();
  ignore (capture ~propagate:true [ binary; "build" ]);
  save ".uf/functions.json" catalog;
  save ".uf/events.json" (Json.from_string (capture [ binary; "event-manifest" ]));
  save ".uf/openapi.json" (Json.from_string api);
  save ".uf/mcp.json" tools;
  save ".uf/discovery.json" (`List (List.map (fun p -> `String p) (Config.anonymous_discovery config)));
  write ".uf/discovery.proto" (read (runtime / "discovery.proto"));
  save ".uf/auth.json" (member "auth" config);
  write ".uf/index.html" (replace "<!--catalog-->" (replace "<" "\\u003c" api) docs);
  write ".uf/client.ml" client;
  write ".uf/client.ts" typescript;
  write ".uf/next" (read binary);
  Unix.chmod ".uf/next" 0o700;
  Desktop.build ();
  save (Proto_lock.path ^ ".next") (Proto_lock.encode proto_lock);
  Sys.rename (Proto_lock.path ^ ".next") Proto_lock.path;
  Sys.rename ".uf/next" server;
  Printf.printf "Built %s → .uf/ (Claude Desktop: .uf/desktop.mcpb)\n%!" (String.concat ", " ids)
