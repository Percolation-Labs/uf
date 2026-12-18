(* The Homebrew entry point uses only the standard library. It can bootstrap
   a new switch before any of the application's dependencies are installed. *)
let ( / ) = Filename.concat
let self = Unix.realpath Sys.executable_name

let root =
  if Filename.basename self = "uf" then Filename.dirname self
  else Filename.dirname (Filename.dirname self)

let version = "0.5.0"

let init kind dest =
  let extra =
    match kind with
    | "" -> []
    | "orders" -> [ "requests.json"; "checks.json" ]
    | "bank" -> [ "uf.json"; "compose.yaml"; "init.sql"; "uf.lock"; "requests.json" ]
    | "workflows" ->
        [ "uf.json"; "compose.yaml"; "init.sql"; "platform.sql"; "checks.json"; "requests.json" ]
    | "platform" -> [ "uf.json"; "compose.yaml"; "init.sql"; "platform.sql"; "checks.json" ]
    | _ -> failwith "Unknown project template"
  in
  Unix.mkdir dest 0o700;
  List.iter
    (fun file ->
      let read dir name =
        In_channel.with_open_bin (root / "examples" / dir / name) In_channel.input_all
      in
      let data =
        match (kind, file) with
        | "workflows", "init.sql" -> read "platform" file ^ "\n" ^ read kind "grants.sql"
        | "workflows", ("uf.json" | "compose.yaml" | "platform.sql") -> read "platform" file
        | _ -> read kind file
      in
      Out_channel.with_open_bin (dest / file) (fun out -> output_string out data))
    ("functions.ml" :: extra);
  Out_channel.with_open_text (dest / ".gitignore") (fun out -> output_string out ".uf/\n.env\n")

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

let () =
  ignore (Unix.umask 0o077);
  try
    match Array.to_list Sys.argv |> List.tl with
    | [ "--version" ] -> print_endline ("uf " ^ version)
    | [ "init"; dest ] when not (String.starts_with ~prefix:"-" dest) -> init "" dest
    | [ "init"; flag; dest ] when String.starts_with ~prefix:"--" flag ->
        init (String.sub flag 2 (String.length flag - 2)) dest
    | [ "init"; dest; flag ] when String.starts_with ~prefix:"--" flag ->
        init (String.sub flag 2 (String.length flag - 2)) dest
    | [ "setup" ] ->
        opam [ "install"; "--deps-only"; root / "runtime" / "uf.opam" ];
        ignore (driver true)
    | [ "run"; "--help" ] when not (Sys.file_exists ".uf/functions.json") ->
        print_endline "usage: uf run FUNCTION [flags]\nRun uf build to generate function commands."
    | args -> Unix.execv (driver false) (Array.of_list (self :: args))
  with
  | Sys_error msg | Failure msg ->
      prerr_endline ("uf: " ^ msg);
      exit 1
  | Unix.Unix_error (e, fn, path) ->
      Printf.eprintf "uf: %s %s: %s\n" fn path (Unix.error_message e);
      exit 1
