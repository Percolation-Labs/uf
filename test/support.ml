open Lwt.Syntax
open Yojson.Safe.Util

let root = Sys.getenv "UF_TEST_ROOT"
let uf = Option.value (Sys.getenv_opt "UF_BIN") ~default:(root ^ "/uf")
let run = Lwt_main.run
let json = Yojson.Safe.from_string
let text = Yojson.Safe.to_string
let read p = In_channel.with_open_bin p In_channel.input_all
let write p s = Out_channel.with_open_bin p (fun out -> output_string out s)
let load p = json (read p)
let save p v = write p (text v)
let field j k = member k j
let string j k = field j k |> to_string
let list j k = field j k |> to_list
let eq a b = if not (Yojson.Safe.equal a b) then failwith ("expected " ^ text b ^ ", got " ^ text a)

let contains s needle =
  try
    ignore (Str.search_forward (Str.regexp_string needle) s 0);
    true
  with Not_found -> false

let has s needle = if not (contains s needle) then failwith ("missing " ^ needle ^ " in " ^ s)
let replace s old value = Str.global_replace (Str.regexp_string old) value s
let edit p old value = write p (replace (read p) old value)
let env key value = Unix.putenv key value
let q s = "'" ^ replace s "'" "''" ^ "'"
let fixture name = read (root ^ "/test/fixtures/" ^ name ^ ".ml")

let command ?(trim = true) ?(input = "") ?(deny = false) args =
  let process = Lwt_process.open_process_full ~timeout:180. ("", Array.of_list args) in
  let output = Lwt_io.read process#stdout and errors = Lwt_io.read process#stderr in
  let* () = Lwt_io.write process#stdin input in
  let* () = Lwt_io.close process#stdin in
  let* out = output and* err = errors in
  let+ status = process#status in
  if status <> Unix.WEXITED 0 <> deny then
    failwith (String.concat " " (List.filteri (fun i _ -> i < 3) args) ^ "\n" ^ err ^ out);
  if deny then err ^ out else if trim then String.trim out else out

let cmd ?trim ?input ?deny args = run (command ?trim ?input ?deny args)
let cli ?(body = `Null) ?deny args = cmd ~input:(text body) ?deny (uf :: args)
let order = json {|{"units":3,"price":4}|}
let local ?(body = order) name args = cli ~body ("call" :: name :: args) |> json
let status id = cli [ "status"; id ] |> json
let work ?(queue = "default") () = cli [ "worker"; "--once"; "--queue"; queue ] |> json
let sleep n = run (Lwt_unix.sleep n)

let wait ?(seconds = 20.) predicate =
  let deadline = Unix.gettimeofday () +. seconds in
  let rec loop () =
    if predicate () then ()
    else (
      if Unix.gettimeofday () > deadline then failwith "condition timed out";
      sleep 0.03;
      loop ())
  in
  loop ()

let port () =
  let rec choose () =
    let a = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
    let b = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
    Fun.protect
      ~finally:(fun () ->
        Unix.close a;
        Unix.close b)
      (fun () ->
        Unix.bind a (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
        let n = match Unix.getsockname a with Unix.ADDR_INET (_, n) -> n | _ -> assert false in
        try
          Unix.bind b (Unix.ADDR_INET (Unix.inet_addr_loopback, n + 1));
          n
        with Unix.Unix_error (Unix.EADDRINUSE, _, _) -> choose ())
  in
  choose ()

let url port = "http://127.0.0.1:" ^ string_of_int port
let auth token = if token = "" then [] else [ ("authorization", "Bearer " ^ token) ]

let request ?chunked ?(headers = []) ?(body = "") ?(meth = `POST) address =
  let* response, body =
    Cohttp_lwt_unix.Client.call ?chunked meth ~headers:(Cohttp.Header.of_list headers)
      ~body:(Cohttp_lwt.Body.of_string body) (Uri.of_string address)
  in
  let+ raw = Cohttp_lwt.Body.to_string body in
  ( Cohttp.Code.code_of_status (Cohttp.Response.status response),
    Cohttp.Response.headers response,
    raw )

let http ?headers ?(body = `Null) ?meth address =
  let code, headers, raw =
    run (Lwt_unix.with_timeout 45. (fun () -> request ?headers ~body:(text body) ?meth address))
  in
  (code, headers, try json raw with _ -> `String raw)

let token ?(subject = "sam") ?scopes () =
  cli ([ "token"; subject ] @ match scopes with None -> [] | Some s -> [ "--scopes"; s ])

let bearer () = auth (Option.value (Sys.getenv_opt "UF_TOKEN") ~default:"")
let post base name body = http ~headers:(bearer ()) ~body (base ^ "/" ^ name)
let get base path = http ~headers:(bearer ()) ~meth:`GET (base ^ path)
let result (_, _, j) = j
let code (c, _, _) = c

let mcp ?headers base method_ params =
  let headers = Option.value headers ~default:(bearer ()) in
  http ~headers
    ~body:
      (`Assoc
         [
           ("jsonrpc", `String "2.0");
           ("id", `Int 1);
           ("method", `String method_);
           ("params", params);
         ])
    (base ^ "/mcp")

let tool base name args =
  mcp base "tools/call" (`Assoc [ ("name", `String name); ("arguments", args) ]) |> result

let started = ref []

let spawn args =
  let log = Unix.openfile "process.log" [ Unix.O_WRONLY; Unix.O_CREAT; Unix.O_APPEND ] 0o600 in
  let p =
    Lwt_process.open_process_none ~stdout:(`FD_copy log) ~stderr:(`FD_copy log)
      ("", Array.of_list args)
  in
  Unix.close log;
  started := p :: !started;
  p

let alive p = p#state = Lwt_process.Running

let stop p =
  if alive p then p#kill Sys.sigterm;
  try ignore (run (Lwt_unix.with_timeout 10. (fun () -> p#status)))
  with Lwt_unix.Timeout ->
    p#kill Sys.sigkill;
    ignore (run p#status);
    failwith "process failed to drain"

let with_server ?(consumers = 0) f =
  let n = port () in
  let base = url n in
  let p =
    spawn [ uf; "serve"; "--port"; string_of_int n; "--consumers"; string_of_int consumers ]
  in
  Fun.protect
    ~finally:(fun () -> stop p)
    (fun () ->
      wait (fun () ->
          assert (alive p);
          try code (http ~meth:`GET (base ^ "/docs")) = 200 with Unix.Unix_error _ -> false);
      f base n p)

let project = "uf-ocaml-" ^ string_of_int (Unix.getpid ())
let compose args = cmd ("docker" :: "compose" :: "-p" :: project :: args)

let sql ?(deny = false) statement =
  cmd ~deny ~input:statement
    [
      "docker";
      "compose";
      "-p";
      project;
      "exec";
      "-T";
      "db";
      "psql";
      "-U";
      "postgres";
      "-v";
      "ON_ERROR_STOP=1";
      "-XqAt";
      "-f";
      "-";
    ]

let grant name scope =
  ignore
    (sql
       ("insert into uf.grants values ('sam'," ^ q name ^ "," ^ q scope
      ^ ") on conflict(subject,fn) do update set scope=excluded.scope"))

let rec remove path =
  if (Unix.lstat path).Unix.st_kind = Unix.S_DIR then (
    Array.iter (fun p -> remove (path ^ "/" ^ p)) (Sys.readdir path);
    Unix.rmdir path)
  else Unix.unlink path

let with_project ?(db = false) kind f =
  let cwd = Sys.getcwd () in
  let tmp = Filename.temp_file "uf-tests-" "" in
  Sys.remove tmp;
  Unix.mkdir tmp 0o700;
  Sys.chdir tmp;
  started := [];
  Fun.protect
    ~finally:(fun () ->
      List.iter (fun p -> try stop p with _ -> ()) !started;
      if db && Sys.file_exists "compose.yaml" then ignore (compose [ "down"; "-v" ]);
      Sys.chdir cwd;
      remove tmp)
    (fun () ->
      ignore (cli ([ "init" ] @ (if kind = "" then [] else [ "--" ^ kind ]) @ [ "app" ]));
      Sys.chdir "app";
      if db then (
        let n = string_of_int (port ()) in
        List.iter (fun p -> edit p "3392" n) [ "uf.json"; "compose.yaml" ];
        ignore (cli [ "key" ]);
        ignore (compose [ "up"; "-d"; "--wait" ]));
      f ())

let build () = ignore (cli [ "build" ])
let login () = env "UF_TOKEN" (token ())

let drain id =
  let rec loop n =
    let s = status id in
    if List.mem (string s "state") [ "succeeded"; "failed"; "rejected" ] then s
    else (
      assert (n > 0);
      ignore (work ());
      loop (n - 1))
  in
  loop 50

let claim id = json (sql ("select api.uf_claim(build) from uf.runs where id=" ^ q id))

let finish ?(outcome = "done") job value =
  json
    (sql
       ("select api.uf_finish("
       ^ q (string job "run_id")
       ^ ","
       ^ q (string job "lease")
       ^ "," ^ q outcome ^ ","
       ^ q (text value)
       ^ ")"))

let mock handler f =
  let n = port () and stop, wake = Lwt.wait () in
  let callback _ req body =
    let* raw = Cohttp_lwt.Body.to_string body in
    handler req raw
  in
  let server =
    Cohttp_lwt_unix.Server.create ~stop
      ~mode:(`TCP (`Port n))
      (Cohttp_lwt_unix.Server.make ~callback ())
  in
  Lwt.async (fun () -> server);
  Fun.protect
    ~finally:(fun () ->
      Lwt.wakeup_later wake ();
      run server)
    (fun () -> f (url n))

let reply ?(code = 200) j =
  Cohttp_lwt_unix.Server.respond_string ~status:(Cohttp.Code.status_of_code code) ~body:(text j) ()
