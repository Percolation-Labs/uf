open Common

let ufs_dir = ".ufs"
let data_dir = ufs_dir / "data"
let gitignore_path = ufs_dir / ".gitignore"
let endpoint_path = ufs_dir / "endpoint.json"
let lifeline_path = ufs_dir / "lifeline"
let log_path = ufs_dir / "recollectd.log"
let lock_path = ufs_dir / "start.lock"
let local_stream = "uf.local"

let recollect_version () =
  match Sys.getenv_opt "UF_RECOLLECT_VERSION" with
  | Some v when String.trim v <> "" -> String.trim v
  | _ -> "0.1.0"

let cache_root () =
  match Sys.getenv_opt "XDG_CACHE_HOME" with
  | Some path when not (Filename.is_relative path) -> path
  | _ -> Sys.getenv "HOME" / ".cache"

let cached_binary_path () =
  cache_root () / "uf" / "recollect" / recollect_version () / "recollectd"

let mkdir_p path =
  let rec ensure p =
    if p = "" || p = "." || p = "/" || Sys.file_exists p then ()
    else (
      ensure (Filename.dirname p);
      try Unix.mkdir p 0o700 with Unix.Unix_error (Unix.EEXIST, _, _) -> ())
  in
  ensure path

let is_executable path =
  try
    let st = Unix.stat path in
    st.Unix.st_kind = Unix.S_REG && st.Unix.st_perm land 0o111 <> 0
  with Unix.Unix_error _ -> false

let find_on_path name =
  match Sys.getenv_opt "PATH" with
  | None -> None
  | Some path ->
      String.split_on_char ':' path
      |> List.find_map (fun dir ->
          let candidate = (if dir = "" then "." else dir) / name in
          if is_executable candidate then Some candidate else None)

let resolve_binary () =
  match Sys.getenv_opt "UF_RECOLLECT_BIN" with
  | Some bin when String.trim bin <> "" ->
      if is_executable bin then Some bin
      else fail "UF_RECOLLECT_BIN is not an executable file: %s" bin
  | _ ->
      let cached = cached_binary_path () in
      if is_executable cached then Some cached else find_on_path "recollectd"

let sha256_file path =
  let module Hash = Digestif.SHA256 in
  let ic = open_in_bin path in
  Fun.protect
    ~finally:(fun () -> close_in_noerr ic)
    (fun () ->
      let buf = Bytes.create 65536 in
      let rec loop ctx =
        let n = input ic buf 0 (Bytes.length buf) in
        if n = 0 then Hash.get ctx |> Hash.to_hex
        else loop (Hash.feed_bytes ctx ~off:0 ~len:n buf)
      in
      loop Hash.empty)

let download_binary () =
  match resolve_binary () with
  | Some _ -> ()
  | None -> (
      match Sys.getenv_opt "UF_RECOLLECT_RELEASE_URL" with
      | Some url when String.trim url <> "" ->
          let target = cached_binary_path () in
          let dir = Filename.dirname target in
          mkdir_p dir;
          let tmp = Printf.sprintf "%s.%d.tmp" target (Unix.getpid ()) in
          Fun.protect
            ~finally:(fun () ->
              if Sys.file_exists tmp then try Unix.unlink tmp with Unix.Unix_error _ -> ())
            (fun () ->
              run ~label:"curl" [ "curl"; "-fsSL"; "-o"; tmp; "--"; String.trim url ];
              (match Sys.getenv_opt "UF_RECOLLECT_SHA256" with
              | Some expected when String.trim expected <> "" ->
                  let actual = sha256_file tmp in
                  if String.lowercase_ascii actual <> String.lowercase_ascii (String.trim expected)
                  then fail "recollectd SHA-256 mismatch (expected %s, got %s)" expected actual
              | _ -> ());
              Unix.chmod tmp 0o700;
              Sys.rename tmp target)
      | _ ->
          prerr_endline
            "uf: note: recollectd not found (install recollectd on PATH, set UF_RECOLLECT_BIN, or \
             set UF_RECOLLECT_RELEASE_URL for local Recollect)")

let ensure_ufs_layout () =
  mkdir_p ufs_dir;
  mkdir_p data_dir;
  if not (Sys.file_exists gitignore_path) then write gitignore_path "*\n"

(* Minimal synchronous HTTP/1.1 GET on 127.0.0.1 so we avoid initializing Lwt
   before fork/execve. *)
let http_get_local ~port ~path =
  let fd = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.set_close_on_exec fd;
  Fun.protect
    ~finally:(fun () -> try Unix.close fd with Unix.Unix_error _ -> ())
    (fun () ->
      Unix.setsockopt_float fd Unix.SO_RCVTIMEO 1.5;
      Unix.setsockopt_float fd Unix.SO_SNDTIMEO 1.5;
      Unix.connect fd (Unix.ADDR_INET (Unix.inet_addr_loopback, port));
      let req =
        Printf.sprintf "GET %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nConnection: close\r\n\r\n" path
          port
      in
      let rec send_all off len =
        if len > 0 then (
          let n = Unix.write_substring fd req off len in
          send_all (off + n) (len - n))
      in
      send_all 0 (String.length req);
      let buf = Buffer.create 1024 in
      let chunk = Bytes.create 4096 in
      let rec read_all () =
        let n = Unix.read fd chunk 0 (Bytes.length chunk) in
        if n > 0 then (
          if Buffer.length buf + n > 256 * 1024 then failwith "health response too large";
          Buffer.add_subbytes buf chunk 0 n;
          read_all ())
      in
      read_all ();
      let raw = Buffer.contents buf in
      match Str.bounded_split (Str.regexp "\r\n\r\n") raw 2 with
      | [ head; body ] -> (
          match String.split_on_char '\n' head with
          | status_line :: _ -> (
              match String.split_on_char ' ' (String.trim status_line) with
              | _ :: code_s :: _ -> (
                  match int_of_string_opt code_s with
                  | Some code -> Some (code, body)
                  | None -> None)
              | _ -> None)
          | [] -> None)
      | _ -> None)

type endpoint_info = {
  url : string;
  port : int;
  stream : string option;
  lineage : string option;
}

let read_endpoint () =
  if not (Sys.file_exists endpoint_path) then None
  else
    try
      let doc = json endpoint_path in
      let port_opt =
        match member "port" doc with `Int p when p > 0 && p < 65536 -> Some p | _ -> None
      in
      let url_opt =
        match member "url" doc with
        | `String s when String.trim s <> "" -> Some (String.trim s)
        | _ -> Option.map (Printf.sprintf "http://127.0.0.1:%d") port_opt
      in
      let opt_str k =
        match member k doc with `String s when String.trim s <> "" -> Some s | _ -> None
      in
      match url_opt with
      | None -> None
      | Some url -> (
          let uri = Uri.of_string url in
          let host_ok =
            match Uri.host uri with Some ("127.0.0.1" | "localhost") -> true | _ -> false
          in
          let port = match Uri.port uri with Some p -> Some p | None -> port_opt in
          match (Uri.scheme uri, host_ok, port) with
          | Some "http", true, Some p when p > 0 && p < 65536 ->
              Some { url; port = p; stream = opt_str "stream"; lineage = opt_str "lineage" }
          | _ -> None)
    with _ -> None

let verify_health ep =
  try
    match http_get_local ~port:ep.port ~path:"/health" with
    | Some (200, body) ->
        let doc = Json.from_string body in
        let status_ok = member "status" doc = `String "ok" in
        let expected_stream = Option.value ep.stream ~default:local_stream in
        let stream_ok =
          expected_stream = local_stream && member "stream" doc = `String expected_stream
        in
        let lineage_ok =
          match member "lineage" doc with
          | `String l when String.trim l <> "" -> (
              match ep.lineage with None -> true | Some expected -> l = expected)
          | _ -> false
        in
        status_ok && stream_ok && lineage_ok
    | _ -> false
  with _ -> false

let connect_lifeline ~inherit_fd () =
  if not (Sys.file_exists lifeline_path) then None
  else
    let fd = Unix.socket Unix.PF_UNIX Unix.SOCK_STREAM 0 in
    if inherit_fd then Unix.clear_close_on_exec fd else Unix.set_close_on_exec fd;
    try
      Unix.connect fd (Unix.ADDR_UNIX lifeline_path);
      Some fd
    with Unix.Unix_error _ ->
      (try Unix.close fd with Unix.Unix_error _ -> ());
      None

let try_attach ~inherit_fd () =
  match read_endpoint () with
  | None -> None
  | Some ep -> (
      match connect_lifeline ~inherit_fd () with
      | None -> None
      | Some fd ->
          if verify_health ep then Some (ep.url, fd)
          else (
            (try Unix.close fd with Unix.Unix_error _ -> ());
            None))

let spawn_detached ~bin ~secret =
  let argv =
    [|
      bin;
      "--dir";
      data_dir;
      "--host";
      "127.0.0.1";
      "--port";
      "0";
      "--stream";
      local_stream;
      "--max-retry-entries";
      "0";
      "--auth-mode";
      "dev-hs256";
      "--auth-issuer";
      "uf-local";
      "--auth-audience";
      "recollect";
      "--endpoint-file";
      endpoint_path;
      "--lifeline";
      lifeline_path;
      "--idle-shutdown-ms";
      "5000";
    |]
  in
  let child_env = env [ ("UF_SECRET", Some secret) ] in
  flush_all ();
  match Unix.fork () with
  | 0 -> (
      (try ignore (Unix.setsid ()) with Unix.Unix_error _ -> ());
      match Unix.fork () with
      | 0 -> (
          try
            let devnull = Unix.openfile "/dev/null" [ Unix.O_RDONLY ] 0 in
            let logfd =
              Unix.openfile log_path [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_APPEND ] 0o600
            in
            Unix.dup2 devnull Unix.stdin;
            Unix.dup2 logfd Unix.stdout;
            Unix.dup2 logfd Unix.stderr;
            Unix.close devnull;
            Unix.close logfd;
            Unix.execve bin argv child_env
          with exn ->
            (try
               let oc = open_out_gen [ Open_wronly; Open_creat; Open_append ] 0o600 log_path in
               output_string oc ("exec failed: " ^ Printexc.to_string exn ^ "\n");
               close_out oc
             with _ -> ());
            Unix._exit 127)
      | _ -> Unix._exit 0)
  | pid -> ignore (waitpid [] pid)

let log_tail () =
  if not (Sys.file_exists log_path) then ""
  else
    try
      let data = read log_path in
      let len = String.length data in
      let tail = if len > 400 then String.sub data (len - 400) 400 else data in
      let trimmed = String.trim tail in
      if trimmed = "" then "" else "\n" ^ trimmed
    with _ -> ""

let ensure_local ~inherit_fd () =
  ensure_ufs_layout ();
  let lock = Unix.openfile lock_path [ Unix.O_CREAT; Unix.O_RDWR; Unix.O_CLOEXEC ] 0o600 in
  Fun.protect
    ~finally:(fun () -> try Unix.close lock with Unix.Unix_error _ -> ())
    (fun () ->
      Unix.lockf lock Unix.F_LOCK 0;
      match try_attach ~inherit_fd () with
      | Some attached -> attached
      | None ->
          let bin =
            match resolve_binary () with
            | Some b -> b
            | None ->
                failwith
                  "Could not find recollectd binary. Run `uf setup`, add `recollectd` to PATH, or \
                   set UF_RECOLLECT_BIN."
          in
          let unlink_if_exists p =
            try Unix.unlink p with Unix.Unix_error (Unix.ENOENT, _, _) -> ()
          in
          unlink_if_exists endpoint_path;
          unlink_if_exists lifeline_path;
          let secret = Config.key () in
          spawn_detached ~bin ~secret;
          let deadline = Unix.gettimeofday () +. 5.0 in
          let rec poll () =
            match try_attach ~inherit_fd () with
            | Some attached -> attached
            | None ->
                if Unix.gettimeofday () >= deadline then
                  fail "Local recollectd failed to start within 5s%s" (log_tail ());
                Unix.sleepf 0.025;
                poll ()
          in
          poll ())

let prepare ?(inherit_fd = false) () =
  match Config.recollect (Config.project ()) with
  | None -> ([], ignore)
  | Some (Config.Remote { url; namespace }) ->
      ([ ("UF_RECOLLECT_URL", Some url); ("UF_RECOLLECT_NAMESPACE", Some namespace) ], ignore)
  | Some (Config.Local { namespace }) ->
      let url, fd = ensure_local ~inherit_fd () in
      let closed = ref false in
      let cleanup () =
        if not !closed then (
          closed := true;
          try Unix.close fd with Unix.Unix_error _ -> ())
      in
      let token = Config.recollect_token "uf-local" in
      let changes =
        [
          ("UF_RECOLLECT_URL", Some url);
          ("UF_RECOLLECT_NAMESPACE", Some namespace);
          ("UF_RECOLLECT_TOKEN", Some token);
        ]
      in
      (changes, cleanup)

let with_recollect f =
  let changes, cleanup = prepare ~inherit_fd:false () in
  Fun.protect ~finally:cleanup (fun () -> f ~changes)
