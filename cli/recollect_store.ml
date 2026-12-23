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

let default_release_url () =
  try
    let os =
      match String.trim (capture [ "uname"; "-s" ]) with
      | "Darwin" -> Some "darwin"
      | "Linux" -> Some "linux"
      | _ -> None
    and arch =
      match String.trim (capture [ "uname"; "-m" ]) with
      | "arm64" | "aarch64" -> Some "arm64"
      | "x86_64" | "amd64" -> Some "x86_64"
      | _ -> None
    in
    match (os, arch) with
    | Some os, Some arch ->
        Some
          (Printf.sprintf
             "https://github.com/Percolation-Labs/ufs/releases/download/v%s/recollectd-%s-%s.tar.gz"
             (recollect_version ()) os arch)
    | _ -> None
  with _ -> None

let download_binary () =
  match resolve_binary () with
  | Some _ -> ()
  | None -> (
      let explicit, url_opt =
        match Sys.getenv_opt "UF_RECOLLECT_RELEASE_URL" with
        | Some url when String.trim url <> "" -> (true, Some (String.trim url))
        | _ -> (false, default_release_url ())
      in
      let note () =
        prerr_endline
          "uf: note: recollectd not downloaded (set UF_RECOLLECT_BIN, install \
           percolation-labs/ufs/recollectd, or build Percolation-Labs/ufs)"
      in
      match url_opt with
      | None -> note ()
      | Some url ->
          let target = cached_binary_path () in
          mkdir_p (Filename.dirname target);
          let tmp = Printf.sprintf "%s.%d.tmp" target (Unix.getpid ()) in
          let fetch () =
            Fun.protect
              ~finally:(fun () ->
                if Sys.file_exists tmp then try Unix.unlink tmp with Unix.Unix_error _ -> ())
              (fun () ->
                let flags = if explicit then "-fsSL" else "-fsL" in
                run ~label:"curl" [ "curl"; flags; "--connect-timeout"; "5"; "-o"; tmp; "--"; url ];
                (match Sys.getenv_opt "UF_RECOLLECT_SHA256" with
                | Some expected when String.trim expected <> "" ->
                    let actual = sha256_file tmp in
                    if String.lowercase_ascii actual <> String.lowercase_ascii (String.trim expected)
                    then fail "recollectd SHA-256 mismatch (expected %s, got %s)" expected actual
                | _ -> ());
                if String.ends_with ~suffix:".tar.gz" url || String.ends_with ~suffix:".tgz" url then (
                  let extract = tmp ^ ".d" in
                  mkdir_p extract;
                  Fun.protect
                    ~finally:(fun () -> ignore (wait (spawn [ "rm"; "-rf"; extract ])))
                    (fun () ->
                      run ~label:"tar" [ "tar"; "-xzf"; tmp; "-C"; extract ];
                      let extracted = extract / "recollectd" in
                      if not (Sys.file_exists extracted) then
                        fail "recollectd binary not found in archive";
                      Unix.chmod extracted 0o700;
                      Sys.rename extracted target))
                else (
                  Unix.chmod tmp 0o700;
                  Sys.rename tmp target))
          in
          if explicit then fetch () else try fetch () with _ -> note ())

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

let resolve_conn changes =
  let find k =
    match List.assoc_opt k changes with
    | Some (Some v) when String.trim v <> "" -> Some (String.trim v)
    | _ -> (
        match Sys.getenv_opt k with
        | Some v when String.trim v <> "" -> Some (String.trim v)
        | _ -> None)
  in
  let url =
    match find "UF_RECOLLECT_URL" with
    | Some u -> u
    | None -> failwith "Recollect is not configured in uf.json and UF_RECOLLECT_URL is unset"
  in
  let base =
    let rec trim n = if n > 0 && url.[n - 1] = '/' then trim (n - 1) else String.sub url 0 n in
    trim (String.length url)
  in
  (base, find "UF_RECOLLECT_TOKEN")

let http_call ~meth ~url ?body token =
  let open Lwt.Syntax in
  let headers =
    Cohttp.Header.of_list
      ((match token with Some t -> [ ("Authorization", "Bearer " ^ t) ] | None -> [])
      @ match body with Some _ -> [ ("Content-Type", "application/json") ] | None -> [])
  in
  let uri = Uri.of_string url in
  Lwt_main.run
    (Lwt_unix.with_timeout 15. (fun () ->
         let* res, resp_body =
           match (meth, body) with
           | `POST, Some raw ->
               Cohttp_lwt_unix.Client.post ~headers ~body:(Cohttp_lwt.Body.of_string raw) uri
           | _ -> Cohttp_lwt_unix.Client.get ~headers uri
         in
         let+ raw = Cohttp_lwt.Body.to_string resp_body in
         (Cohttp.Code.code_of_status (Cohttp.Response.status res), raw)))

let apply_json source =
  let raw =
    if source = "-" then In_channel.input_all In_channel.stdin else read source
  in
  let doc = Json.from_string raw in
  let path, payload =
    match doc with
    | `List _ -> ("/v1/append-batch", `Assoc [ ("atomic", `Bool true); ("events", doc) ])
    | `Assoc fields when List.mem_assoc "events" fields -> ("/v1/append-batch", doc)
    | `Assoc _ -> ("/v1/append", doc)
    | _ -> failwith "Expected a JSON event object, event array, or {\"events\": [...]}"
  in
  with_recollect (fun ~changes ->
      let base, token = resolve_conn changes in
      let code, resp = http_call ~meth:`POST ~url:(base ^ path) ~body:(Json.to_string payload) token in
      if code >= 200 && code < 300 then print_endline resp
      else fail "recollect %s failed (HTTP %d): %s" path code resp)

let graph ~entity_type ~key ~direction ?depth ?valid_at ?known_at () =
  with_recollect (fun ~changes ->
      let base, token = resolve_conn changes in
      let query =
        [
          ("type", entity_type);
          ("key", key);
          ("direction", direction);
          ("include_payload", "true");
        ]
        @ (match depth with Some d -> [ ("depth", d) ] | None -> [])
        @ (match valid_at with Some v -> [ ("valid_at", v) ] | None -> [])
        @ match known_at with Some k -> [ ("known_at", k) ] | None -> []
      in
      let uri = Uri.add_query_params' (Uri.of_string (base ^ "/v1/graph")) query in
      let code, resp = http_call ~meth:`GET ~url:(Uri.to_string uri) token in
      if code = 200 then print_endline resp
      else fail "recollect /v1/graph failed (HTTP %d): %s" code resp)
