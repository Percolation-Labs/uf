open Common
open Arguments

let execute ?(recollect = false) ?(changes = []) args =
  let recollect_changes, cleanup =
    if recollect then Recollect_store.prepare ~inherit_fd:true () else ([], ignore)
  in
  try
    let environment = env (changes @ recollect_changes @ Config.credentials ()) in
    Unix.execve server (argv ("uf" :: args)) environment
  with exn ->
    cleanup ();
    raise exn

let call name flags body =
  ignore (Config.bearer ());
  let changes =
    [ ("UF_KEY", List.assoc_opt "--key" flags); ("UF_AT", List.assoc_opt "--at" flags) ]
  in
  Option.iter (fun data -> with_input data (fun fd -> Unix.dup2 fd Unix.stdin)) body;
  execute ~recollect:true ~changes [ "call"; name ]

let default_scopes () =
  if not (Sys.file_exists ".uf/functions.json") then ""
  else
    entries ()
    |> List.concat_map (fun entry -> String.split_on_char ' ' (lookup "scope" entry))
    |> List.sort_uniq compare |> String.concat " "

let token args =
  if has "auth" (Config.project ()) then failwith "Use an access token issued by your OIDC provider";
  let fields, pos = simple [ "--scopes" ] args in
  let subject = match pos with [] -> "sam" | [ s ] -> s | _ -> failwith "Expected one subject" in
  let scopes =
    match List.assoc_opt "--scopes" fields with
    | Some s -> s
    | None -> default_scopes ()
  in
  print_endline (Config.token subject scopes)

let tcp_reachable port =
  let fd = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Unix.set_close_on_exec fd;
  Fun.protect
    ~finally:(fun () -> try Unix.close fd with Unix.Unix_error _ -> ())
    (fun () ->
      try
        Unix.connect fd (Unix.ADDR_INET (Unix.inet_addr_loopback, port));
        true
      with Unix.Unix_error _ -> false)

let discover_uf_endpoint () =
  let path = ".uf/endpoint.json" in
  if not (Sys.file_exists path) then None
  else
    try
      let doc = json path in
      let url = lookup "url" doc in
      let p = member "port" doc |> to_int in
      let pid_alive =
        match member "pid" doc with
        | `Int pid when pid > 0 -> (
            try
              Unix.kill pid 0;
              true
            with
            | Unix.Unix_error (Unix.ESRCH, _, _) -> false
            | Unix.Unix_error _ -> true)
        | _ -> true
      in
      if pid_alive && p > 0 && p < 65536 && tcp_reachable p then Some url else None
    with _ -> None

let env_nonempty key =
  match Sys.getenv_opt key with Some s when String.trim s <> "" -> true | _ -> false

let dedup_changes changes =
  let rec loop seen acc = function
    | [] -> List.rev acc
    | (k, v) :: rest ->
        if List.mem k seen then loop seen acc rest else loop (k :: seen) ((k, v) :: acc) rest
  in
  loop [] [] changes

let parse_exec args =
  let rec loop serve_flag port_opt = function
    | "--" :: rest -> (serve_flag, port_opt, rest)
    | "--serve" :: rest -> loop true port_opt rest
    | "--port" :: p :: rest -> loop serve_flag (Some p) rest
    | arg :: rest when String.starts_with ~prefix:"--port=" arg ->
        let p = String.sub arg 7 (String.length arg - 7) in
        loop serve_flag (Some p) rest
    | ("-h" | "--help") :: _ ->
        usage "exec";
        exit 0
    | arg :: _ when String.starts_with ~prefix:"-" arg -> fail "Unknown argument %s" arg
    | rest -> (serve_flag, port_opt, rest)
  in
  let serve_flag, port_opt, cmd = loop false None args in
  if cmd = [] then failwith "Expected a command to run (usage: uf exec [--serve] [--port PORT] -- COMMAND)";
  (serve_flag, port_opt, cmd)

let wait_exit_code pid =
  match snd (waitpid [] pid) with
  | Unix.WEXITED n -> n
  | Unix.WSIGNALED s -> 128 + s
  | Unix.WSTOPPED _ -> 1

let exec args =
  let serve_flag, port_opt, cmd = parse_exec args in
  let local_auth = not (has "auth" (Config.project ())) in
  let status =
    Recollect_store.with_recollect (fun ~changes:recollect_changes ->
        let run_child extra_changes =
          let child_env = env (dedup_changes (extra_changes @ recollect_changes)) in
          let pid = spawn ~env:child_env cmd in
          wait_exit_code pid
        in
        if serve_flag then (
          let p =
            match port_opt with
            | Some s -> (
                match int_of_string_opt s with
                | Some n when n > 0 && n < 65535 -> string_of_int n
                | _ -> failwith "Invalid port")
            | None -> Verify.port ()
          in
          let port_num = int_of_string p in
          let server_env = env (dedup_changes (recollect_changes @ Config.credentials ())) in
          let null = Unix.openfile "/dev/null" [ Unix.O_WRONLY ] 0 in
          let server_pid =
            Fun.protect
              ~finally:(fun () -> Unix.close null)
              (fun () -> spawn ~env:server_env ~out:null ~err:null [ server; "serve"; p; "0" ])
          in
          Fun.protect
            ~finally:(fun () ->
              try stop server_pid with Unix.Unix_error (Unix.ECHILD, _, _) -> ())
            (fun () ->
              let deadline = Unix.gettimeofday () +. 15.0 in
              let rec wait_ready () =
                (match waitpid [ Unix.WNOHANG ] server_pid with
                | 0, _ -> ()
                | _, Unix.WEXITED code -> fail "uf serve exited early with status %d" code
                | _ -> failwith "uf serve terminated before becoming ready");
                if tcp_reachable port_num then ()
                else if Unix.gettimeofday () >= deadline then
                  failwith "uf serve readiness timed out"
                else (
                  Unix.sleepf 0.025;
                  wait_ready ())
              in
              wait_ready ();
              let uf_url = "http://127.0.0.1:" ^ p in
              let uf_changes =
                ("UF_URL", Some uf_url)
                ::
                (if local_auth && not (env_nonempty "UF_TOKEN") then
                   [ ("UF_TOKEN", Some (Config.token "sam" (default_scopes ()))) ]
                 else [])
              in
              run_child uf_changes))
        else
          let uf_changes =
            if env_nonempty "UF_URL" then []
            else
              match discover_uf_endpoint () with
              | None -> []
              | Some uf_url ->
                  ("UF_URL", Some uf_url)
                  ::
                  (if local_auth && not (env_nonempty "UF_TOKEN") then
                     [ ("UF_TOKEN", Some (Config.token "sam" (default_scopes ()))) ]
                   else [])
          in
          run_child uf_changes)
  in
  if status <> 0 then exit status

let port args =
  let flags, pos = simple [ "--port" ] args in
  no_extra pos;
  let s = Option.value (List.assoc_opt "--port" flags) ~default:"8787" in
  match int_of_string_opt s with
  | Some n when n > 0 && n < 65535 -> string_of_int n
  | _ -> failwith "Invalid port"

let invoke name args =
  let flags, body = operation name args in
  call name flags (Some body)

let main = function
  | [ "--help" ] | [ "-h" ] -> listing false
  | [] ->
      listing false;
      exit 2
  | [ "run"; ("--help" | "-h") ] -> listing true
  | "run" :: name :: args -> invoke name args
  | "exec" :: args -> exec args
  | "recollect" :: "apply" :: [ path ] -> Recollect_store.apply_json path
  | "recollect" :: "graph" :: args ->
      let flags, pos = simple [ "--direction"; "--depth"; "--valid-at"; "--known-at" ] args in
      let entity_type, key =
        match pos with
        | [ t; k ] -> (t, k)
        | _ -> failwith "Usage: uf recollect graph TYPE KEY [--direction out|in|both] [--depth N] [--valid-at MS] [--known-at LSN]"
      in
      let direction = Option.value (List.assoc_opt "--direction" flags) ~default:"out" in
      Recollect_store.graph ~entity_type ~key ~direction
        ?depth:(List.assoc_opt "--depth" flags)
        ?valid_at:(List.assoc_opt "--valid-at" flags)
        ?known_at:(List.assoc_opt "--known-at" flags) ()
  | "recollect" :: _ -> usage "recollect"; exit 2
  | [ "setup" ] -> Recollect_store.download_binary ()
  | cmd :: args when List.mem cmd commands && help args -> usage cmd
  | "preview" :: args ->
      let flags, pos = simple ["--input"] args in
      let name = match pos with [name] -> name | _ ->
        failwith "Usage: uf preview NAME [--input JSON] (or read JSON from stdin)" in
      Option.iter (fun data -> with_input data (fun fd -> Unix.dup2 fd Unix.stdin))
        (List.assoc_opt "--input" flags);
      execute ["preview"; name]
  | [ "topics" ] -> execute [ "topics" ]
  | [ "subscriptions" ] -> execute [ "subscriptions" ]
  | [ "subscriptions"; "retire"; name ] -> execute [ "subscriptions"; "retire"; name ]
  | [ "subscriptions"; "activate"; "--subject"; subject ] ->
      execute [ "subscriptions"; "activate"; subject ]
  | [ ("retry" | "skip") as action; id ] -> execute [action; id]
  | "submit" :: args ->
      let flags, pos = simple ["--topic"; "--idempotency-key"; "--input"] args in
      no_extra pos;
      let topic = match List.assoc_opt "--topic" flags with
        | Some t -> t | None -> failwith "Expected --topic" in
      let entry = match List.find_opt (fun e ->
        has "topic" e && member "name" (member "topic" e) = `String topic) (entries ()) with
        | Some e -> e | None -> failwith "Unknown topic" in
      let key = match List.assoc_opt "--idempotency-key" flags with
        | Some k -> k | None -> failwith "Expected --idempotency-key" in
      call (lookup "name" entry) ["--key",key] (List.assoc_opt "--input" flags)
  | [ "build" ] -> Build.build false
  | [ "bundle"; "--node"; file; name ] -> Desktop.standalone file name
  | [ "build"; "--offline" ] -> Build.build true
  | [ "lock" ] ->
      let config = Config.project () in
      if not (has "postgrest" config) then failwith "Expected PostgREST settings";
      ignore (Config.identity config);
      ignore (Mount.generate ~offline:false ~update:true config)
  | [ "key" ] -> ignore (Config.key ())
  | "token" :: args -> token args
  | "serve" :: args ->
      let flags, pos = simple [ "--port"; "--consumers"; "--queue" ] args in
      no_extra pos;
      let count = Option.value (List.assoc_opt "--consumers" flags) ~default:"0" in
      (match int_of_string_opt count with
      | Some n when n >= 0 && n <= 32 -> ()
      | _ -> failwith "Consumer count must be 0..32");
      let p = Option.value (List.assoc_opt "--port" flags) ~default:"8787" in
      execute ~recollect:true ~changes:["UF_QUEUE", Some (Option.value (List.assoc_opt "--queue" flags) ~default:"default")] [ "serve"; port [ "--port"; p ]; count ]
  | "dev" :: args -> Development.watch (port args)
  | [ "diff"; path ] ->
      (match json path with
       | `Assoc fields when List.mem_assoc "topics" fields -> Development.diff_events path
       | `Assoc _ -> Proto_lock.diff path | _ -> Development.diff path)
  | (("worker" | "observe") as command) :: args ->
      let once = List.mem "--once" args in
      let flags, pos = simple ["--queue"] (List.filter ((<>) "--once") args) in
      no_extra pos;
      execute ~recollect:true ~changes:["UF_QUEUE", Some (Option.value (List.assoc_opt "--queue" flags) ~default:"default")]
        [command; if once then "once" else "loop"]
  | "queue-stats" :: args ->
      let flags, pos = simple ["--queue"] args in no_extra pos;
      execute ~changes:["UF_QUEUE", Some (Option.value (List.assoc_opt "--queue" flags) ~default:"default")]
        ["queue-stats"]
  | [ "check" ] -> Verify.run ()
  | [ "status"; _ ] as args ->
      ignore (Config.bearer ());
      execute args
  | [ "agent" ] as args ->
      ignore (Config.bearer ());
      execute ~recollect:true args
  | [ ("approve" | "reject"); _ ] as args -> execute args
  | "call" :: args -> (
      let flags, pos = simple [ "--key"; "--at" ] args in
      match pos with [ name ] -> call name flags None | _ -> failwith "Expected one function name")
  | cmd :: _ when List.mem cmd commands ->
      usage cmd;
      exit 2
  | name :: args -> invoke name args

let () =
  ignore (Unix.umask 0o077);
  let error msg =
    prerr_endline ("uf: " ^ msg);
    exit 1
  in
  try main (List.tl (Array.to_list Sys.argv)) with
  | Sys.Break -> ()
  | Failure msg | Invalid_argument msg | Sys_error msg | Yojson.Json_error msg | Type_error (msg, _)
    ->
      error msg
  | Unix.Unix_error (e, fn, path) ->
      error (Printf.sprintf "%s %s: %s" fn path (Unix.error_message e))
  | exn -> error (Printexc.to_string exn)
