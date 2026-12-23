(* The Homebrew entry point uses only the standard library. It can bootstrap
   a new switch before any of the application's dependencies are installed. *)
let ( / ) = Filename.concat
let self = Unix.realpath Sys.executable_name

let root =
  if Filename.basename self = "uf" then Filename.dirname self
  else Filename.dirname (Filename.dirname self)

let version = "0.6.0"

(* Identify the launcher and installed source payload, not the caller's project. *)
let build_id () =
  let files =
    List.concat_map
      (fun dir ->
        let base = root / dir in
        Sys.readdir base |> Array.to_list |> List.sort String.compare
        |> List.filter_map (fun name ->
            let path = base / name in
            if Sys.is_directory path || String.starts_with ~prefix:"." name then None
            else Some ((dir / name) ^ ":" ^ Digest.to_hex (Digest.file path))))
      [ "cli"; "runtime" ]
  in
  Digest.to_hex (Digest.string (String.concat "\n" (Digest.to_hex (Digest.file self) :: files)))

let init kind dest =
  let extra =
    match kind with
    | "" -> []
    | "orders" -> [ "requests.json"; "checks.json" ]
    | "conversations" -> [ "uf.json" ]
    | "webhooks" -> [ "uf.json"; "readme.md" ]
    | "bank" -> [ "uf.json"; "compose.yaml"; "init.sql"; "uf.lock"; "requests.json" ]
    | "workflows" ->
        [ "uf.json"; "compose.yaml"; "init.sql"; "platform.sql"; "topics.sql"; "checks.json"; "requests.json" ]
    | "events" | "pipelines" -> [ "uf.json"; "compose.yaml"; "init.sql"; "platform.sql"; "topics.sql" ]
    | "platform" -> [ "uf.json"; "compose.yaml"; "init.sql"; "platform.sql"; "topics.sql"; "checks.json" ]
    | _ -> failwith "Unknown project template"
  in
  let files = "functions.ml" :: extra in
  let exists path =
    try ignore (Unix.lstat path); true
    with Unix.Unix_error (Unix.ENOENT, _, _) -> false in
  List.iter (fun file ->
    if exists (dest / file) then
      failwith ("Refusing to overwrite " ^ (dest / file))) files;
  let ignore_path = dest / ".gitignore" in
  if exists ignore_path && (Unix.lstat ignore_path).Unix.st_kind <> Unix.S_REG then
    failwith ("Expected a regular file: " ^ ignore_path);
  if not (Sys.file_exists dest) then Unix.mkdir dest 0o700;
  List.iter
    (fun file ->
      let read dir name =
        In_channel.with_open_bin (root / "examples" / dir / name) In_channel.input_all
      in
      let data =
        match (kind, file) with
        | "workflows", "init.sql" -> read "platform" file ^ "\n" ^ read kind "grants.sql"
        | ("workflows" | "events" | "pipelines"), ("uf.json" | "compose.yaml" | "platform.sql" | "topics.sql") -> read "platform" file
        | ("events" | "pipelines"), "init.sql" -> read "platform" file ^ "\n" ^ read kind "grants.sql"
        | _ -> read kind file
      in
      Out_channel.with_open_bin (dest / file) (fun out -> output_string out data);
      (* PostgreSQL reads these non-secret bind mounts as a different uid. *)
      if Filename.check_suffix file ".sql" then Unix.chmod (dest / file) 0o644)
    files;
  let previous = if Sys.file_exists ignore_path then
      In_channel.with_open_bin ignore_path In_channel.input_all else "" in
  let lines = String.split_on_char '\n' previous in
  let missing = List.filter (fun line -> not (List.mem line lines)) [".uf/"; ".ufs/"; ".env"] in
  if missing <> [] then
    Out_channel.with_open_bin ignore_path (fun out ->
      output_string out previous;
      if previous <> "" && not (String.ends_with ~suffix:"\n" previous) then output_char out '\n';
      List.iter (fun line -> output_string out (line ^ "\n")) missing)

let opam args =
  let pid =
    Unix.create_process "opam" (Array.of_list ("opam" :: args)) Unix.stdin Unix.stdout Unix.stderr
  in
  match snd (Unix.waitpid [] pid) with
  | Unix.WEXITED 0 -> ()
  | _ -> failwith "Check the active opam switch and run uf setup"

let mkdir path = try Unix.mkdir path 0o700 with Unix.Unix_error (Unix.EEXIST, _, _) -> ()

let driver setup =
  let source = root / "cli" in
  let cache =
    match Sys.getenv_opt "XDG_CACHE_HOME" with
    | Some path when not (Filename.is_relative path) -> path
    | _ -> Sys.getenv "HOME" / ".cache"
  in
  let id = Digest.to_hex (Digest.string root) in
  let dir = cache / "uf" / id in
  let binary = dir / "default" / "main.exe" in
  let stamp = dir / "ready" in
  let stale () =
    (not (Sys.file_exists binary && Sys.file_exists stamp))
    ||
    let built = (Unix.stat stamp).Unix.st_mtime in
    Array.exists
      (fun file ->
        (Filename.check_suffix file ".ml" || file = "dune" || file = "dune-project")
        && (Unix.stat (source / file)).Unix.st_mtime > built)
      (Sys.readdir source)
  in
  if setup || stale () then (
    List.iter mkdir [ cache; cache / "uf" ];
    let lock = Unix.openfile (dir ^ ".lock") [ Unix.O_CREAT; Unix.O_RDWR; Unix.O_CLOEXEC ] 0o600 in
    Fun.protect
      ~finally:(fun () -> Unix.close lock)
      (fun () ->
        Unix.lockf lock Unix.F_LOCK 0;
        if setup || stale () then (
          opam [ "exec"; "--"; "dune"; "build"; "--root"; source; "--build-dir"; dir; "main.exe" ];
          Out_channel.with_open_bin stamp (fun _ -> ()))));
  binary

(* Keep diagnostics in the standard-library bootstrap: setup may be broken. *)
let doctor args =
  let port = ref 8787 and database = ref None in
  let rec options = function
    | [] -> ()
    | "--port" :: value :: rest -> port := int_of_string value; options rest
    | "--postgrest" :: url :: rest -> database := Some url; options rest
    | _ -> failwith "usage: uf doctor [--port PORT] [--postgrest URL]"
  in
  options args;
  if !port < 1 || !port >= 65535 then failwith "Expected port 1..65534 (gRPC uses the next port)";
  let failed = ref false in
  let check label hint args =
    let rd, wr = Unix.pipe ~cloexec:true () in
    let quiet = Unix.openfile "/dev/null" [ Unix.O_WRONLY ] 0 in
    let result =
      try Some (Unix.create_process (List.hd args) (Array.of_list args) Unix.stdin wr quiet)
      with Unix.Unix_error _ -> None
    in
    Unix.close wr; Unix.close quiet;
    let input = Unix.in_channel_of_descr rd in
    let output = Fun.protect ~finally:(fun () -> close_in input)
        (fun () -> In_channel.input_all input |> String.trim) in
    let ok = match result with Some pid -> snd (Unix.waitpid [] pid) = Unix.WEXITED 0 | None -> false in
    if not ok then failed := true;
    Printf.printf "%s %s%s\n%!" (if ok then "OK" else "FAIL") label
      (if ok then (if output = "" then "" else ": " ^ output) else ": " ^ hint);
    if ok then Some output else None
  in
  ignore (check "opam switch" "Install opam and select a switch" ["opam"; "switch"; "show"]);
  let compiler = check "managed OCaml" "Select a switch with OCaml >= 5.2"
      ["opam"; "exec"; "--"; "ocamlc"; "-version"] in
  ignore (check "Dune" "Run uf setup" ["opam"; "exec"; "--"; "dune"; "--version"]);
  ignore (check "protobuf compiler" "Install protobuf (brew install protobuf on macOS)"
      ["opam"; "exec"; "--"; "protoc"; "--version"]);
  ignore (check "runtime libraries" "Run uf setup in this switch"
      (["opam"; "exec"; "--"; "ocamlfind"; "query"] @
       ["dream"; "jose"; "mcp-kit"; "grpc-lwt"; "ocaml-protoc-plugin";
        "ppx_deriving_yojson"; "ppx_deriving_jsonschema"]));
  let shell_compiler = check "shell OCaml" "Put the selected switch on PATH with opam env"
      ["ocamlc"; "-version"] in
  if compiler <> shell_compiler then
    print_endline "NOTE shell and managed OCaml differ; UF builds through opam exec.";
  let recollect_ver =
    match Sys.getenv_opt "UF_RECOLLECT_VERSION" with
    | Some v when String.trim v <> "" -> String.trim v
    | _ -> "0.1.0"
  in
  let cache =
    match Sys.getenv_opt "XDG_CACHE_HOME" with
    | Some path when not (Filename.is_relative path) -> path
    | _ -> Sys.getenv "HOME" / ".cache"
  in
  let is_exec path =
    try
      let st = Unix.stat path in
      st.Unix.st_kind = Unix.S_REG && st.Unix.st_perm land 0o111 <> 0
    with Unix.Unix_error _ -> false
  in
  let find_on_path name =
    match Sys.getenv_opt "PATH" with
    | None -> None
    | Some path ->
        String.split_on_char ':' path
        |> List.find_map (fun dir ->
            let candidate = (if dir = "" then "." else dir) / name in
            if is_exec candidate then Some candidate else None)
  in
  let recollect_bin =
    match Sys.getenv_opt "UF_RECOLLECT_BIN" with
    | Some bin when String.trim bin <> "" ->
        let bin = String.trim bin in
        if is_exec bin then Some bin else None
    | _ ->
        let cached = cache / "uf" / "recollect" / recollect_ver / "recollectd" in
        if is_exec cached then Some cached else find_on_path "recollectd"
  in
  let contains_sub s sub =
    let sl = String.length s and subl = String.length sub in
    let rec loop i =
      if i + subl > sl then false
      else if String.sub s i subl = sub then true
      else loop (i + 1)
    in
    subl = 0 || loop 0
  in
  let needs_local_recollect () =
    if not (Sys.file_exists "uf.json") then false
    else
      try
        let raw = In_channel.with_open_bin "uf.json" In_channel.input_all in
        let compact =
          String.to_seq raw
          |> Seq.filter (function ' ' | '\t' | '\n' | '\r' -> false | _ -> true)
          |> String.of_seq
        in
        contains_sub compact "\"recollect\":\"local\""
        || (contains_sub compact "\"recollect\":{" && contains_sub compact "\"mode\":\"local\"")
      with Sys_error _ -> false
  in
  (match recollect_bin with
  | Some path -> Printf.printf "[ok] recollectd: %s\n%!" path
  | None ->
      let required = needs_local_recollect () in
      if required then failed := true;
      Printf.printf
        "%s recollectd: not found; run uf setup, set UF_RECOLLECT_BIN, or brew install \
         percolation-labs/ufs/recollectd\n%!"
        (if required then "[fail]" else "[warn]"));
  List.iter (fun port ->
      let socket = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
      Fun.protect ~finally:(fun () -> Unix.close socket) (fun () ->
          try
            (* Match a restarting server: closed connections may remain in TIME_WAIT. *)
            Unix.setsockopt socket Unix.SO_REUSEADDR true;
            Unix.bind socket (Unix.ADDR_INET (Unix.inet_addr_loopback, port));
            Printf.printf "OK loopback port %d is available\n" port
          with Unix.Unix_error _ -> failed := true;
            Printf.printf "FAIL loopback port %d unavailable; stop its server or choose --port\n" port))
    [ !port; !port + 1 ];
  Option.iter (fun url ->
      ignore (check "PostgREST" "Check the URL, credentials and database service"
          ["curl"; "--silent"; "--fail"; "--max-time"; "3"; "--output"; "/dev/null"; "--"; url])) !database;
  if !failed then exit 1

let () =
  ignore (Unix.umask 0o077);
  try
    match Array.to_list Sys.argv |> List.tl with
    | [ "doctor"; ("--help" | "-h") ] ->
        print_endline "usage: uf doctor [--port PORT] [--postgrest URL]"
    | "doctor" :: args -> doctor args
    | [ "--version" ] -> Printf.printf "uf %s (build %s)\n" version (String.sub (build_id ()) 0 12)
    | [ "--build-info" ] ->
        Printf.printf "uf %s\nexecutable: %s\nexecutable digest: %s\nsource: %s\n"
          version self (Digest.to_hex (Digest.file self)) root
    | [ "init"; dest ] when not (String.starts_with ~prefix:"-" dest) -> init "" dest
    | [ "init"; flag; dest ] when String.starts_with ~prefix:"--" flag ->
        init (String.sub flag 2 (String.length flag - 2)) dest
    | [ "init"; dest; flag ] when String.starts_with ~prefix:"--" flag ->
        init (String.sub flag 2 (String.length flag - 2)) dest
    | [ "setup" ] ->
        opam [ "install"; "--deps-only"; root / "runtime" / "uf.opam" ];
        Unix.execv (driver true) (Array.of_list [ self; "setup" ])
    | [ "run"; "--help" ] when not (Sys.file_exists ".uf/functions.json") ->
        print_endline "usage: uf run FUNCTION [flags]\nRun uf build to generate function commands."
    | args -> Unix.execv (driver false) (Array.of_list (self :: args))
  with
  | Sys_error msg | Failure msg | Invalid_argument msg ->
      prerr_endline ("uf: " ^ msg);
      exit 1
  | Unix.Unix_error (e, fn, path) ->
      Printf.eprintf "uf: %s %s: %s\n" fn path (Unix.error_message e);
      exit 1
