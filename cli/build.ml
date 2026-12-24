open Common

let app = ".uf/app"
let vendor_dir = app / "vendor"
let source name = Filename.check_suffix name ".ml" || Filename.check_suffix name ".mli"

let files () =
  Sys.readdir runtime |> Array.to_list
  |> List.filter (fun name ->
      source name
      || List.mem name [ "dune"; "dune-project"; "discovery.proto"; "docs.html"; "uf.opam"; ".ocamlformat" ])
  |> List.sort compare

let generated_stems =
  [ "page"; "mounted"; "functions"; "policies"; "frozen"; "client"; "grpc_generated"; "discovery"; "uf" ]

let user_sources runtime_files =
  let reserved =
    generated_stems
    @ List.filter_map
        (fun f -> if source f then Some (Filename.remove_extension f) else None)
        runtime_files
  in
  Sys.readdir "." |> Array.to_list
  |> List.filter (fun name ->
      source name && name <> "functions.ml" && name <> "policies.ml"
      && not (Sys.is_directory name))
  |> List.sort compare
  |> List.map (fun name ->
      let stem = Filename.remove_extension name in
      if List.mem stem reserved then
        fail
          "Local source file %s collides with a UF runtime module; rename it or move it into a \
           local Dune library"
          name;
      name)

let rec rm_rf path =
  if Sys.file_exists path then
    match (Unix.lstat path).st_kind with
    | Unix.S_DIR ->
        Array.iter (fun name -> rm_rf (path / name)) (Sys.readdir path);
        Unix.rmdir path
    | _ -> Unix.unlink path

let skip_vendor_entry name =
  List.mem name [ ".git"; "_build"; ".uf"; ".ufs"; "node_modules"; "dune-workspace" ]

let copy_local_libraries local_libs =
  rm_rf vendor_dir;
  if local_libs = [] then []
  else (
    Unix.mkdir vendor_dir 0o700;
    let cwd_real = Unix.realpath "." in
    let collected = ref [] in
    let rec copy_tree ~depth ~same_root src dst =
      if not (Sys.file_exists dst) then Unix.mkdir dst 0o700;
      Sys.readdir src |> Array.to_list |> List.sort compare
      |> List.iter (fun name ->
          if not (skip_vendor_entry name) then
            let src_path = src / name in
            let dst_path = dst / name in
            match (Unix.lstat src_path).st_kind with
            | Unix.S_DIR ->
                let real = Unix.realpath src_path in
                if not (depth > 0 && real = cwd_real) then
                  copy_tree ~depth:(depth + 1) ~same_root:false src_path dst_path
            | Unix.S_REG ->
                if not (same_root && (source name || name = "uf.json")) then (
                  write dst_path (read src_path);
                  collected := dst_path :: !collected)
            | _ -> ())
    in
    List.iteri
      (fun idx raw_path ->
        if not (Sys.file_exists raw_path && Sys.is_directory raw_path) then
          fail "local_libraries directory not found: %s" raw_path;
        let real = Unix.realpath raw_path in
        let dst = vendor_dir / Printf.sprintf "lib_%d" idx in
        copy_tree ~depth:0 ~same_root:(real = cwd_real) real dst)
      local_libs;
    List.rev !collected)

let clean_stale_sources keep =
  Sys.readdir app |> Array.to_list
  |> List.iter (fun name ->
      if source name && not (List.mem name keep) then Unix.unlink (app / name))

let fingerprint ~runtime_files ~extra_sources ~vendored_files code policies =
  let module Hash = Digestif.SHA256 in
  let feed h (label, path) =
    Hash.feed_string h (label ^ "\000" ^ read path ^ "\000")
  in
  let items =
    ("functions.ml", "functions.ml")
    :: List.map (fun f -> (f, f)) extra_sources
    @ List.map (fun p -> (p, p)) vendored_files
    @ List.filter_map
        (fun f -> if source f then Some (f, runtime / f) else None)
        runtime_files
  in
  List.fold_left feed (Hash.feed_string Hash.empty (code ^ policies)) items
  |> Hash.get |> Hash.to_hex

let prepare config mounted =
  let oidc = Config.identity config in
  let libs = Config.libraries config in
  let local_libs = Config.local_libraries config in
  let runtime_files = files () in
  let extra_sources = user_sources runtime_files in
  List.iter (fun dir -> if not (Sys.file_exists dir) then Unix.mkdir dir 0o700) [ ".uf"; app ];
  let keep =
    runtime_files @ extra_sources
    @ List.map (fun s -> s ^ ".ml") generated_stems
  in
  clean_stale_sources keep;
  List.iter (fun name -> write (app / name) (read (runtime / name))) runtime_files;
  List.iter (fun name -> write (app / name) (read name)) extra_sources;
  let vendored_files = copy_local_libraries local_libs in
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
      (fingerprint ~runtime_files ~extra_sources ~vendored_files
         (mounted ^ String.concat "," (libs @ local_libs))
         policies)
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
