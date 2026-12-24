open Mcp_kit
open Lwt.Syntax
open Yojson.Safe.Util

let json code body =
  let raw = Yojson.Safe.to_string body in
  if String.length raw > Limits.response_bytes then raise (Remote.Rpc 500);
  Dream.json ~code raw

let error ?kind code message =
  let fields = [ ("error", `String message) ] in
  json code (`Assoc (fields @ match kind with None -> [] | Some k -> [ ("code", `String k) ]))

let export () =
  let all = Registry.all "" in
  Registry.validate all;
  let entries = Registry.public all in
  let emit doc = print_endline (Yojson.Safe.to_string doc) in
  emit (`List (List.map Operation.describe entries));
  print_endline (Reference.openapi entries);
  emit (`List (Adapter.describe entries));
  print_endline (Registry.snapshot all)

let mcp_dispatch entries invoke resume msg =
  let entries = Adapter.tools entries in
  let pending = ref None in
  let server = Server.create ~name:"uf" ~version:"0.5.0" () in
  let server =
    Result.get_ok (Server.add_tools server (List.map (Adapter.tool pending invoke resume) entries))
  in
  let frame = Server.dispatch_http_json server msg in
  match (!pending, frame) with
  | Some run, Some _ ->
      let* result =
        Lwt.catch run (function
          | Limits.Busy -> Lwt.return (Tool.error_text "Server busy")
          | Lwt_unix.Timeout -> Lwt.return (Tool.error_text "Execution deadline exceeded")
          | Remote.Rpc code -> Lwt.return (Tool.error_text (Printf.sprintf "RPC failed (%d)" code))
          | _ -> Lwt.return (Tool.error_text "RPC failed"))
      in
      json 200
        (`Assoc
           [
             ("jsonrpc", `String "2.0");
             ("id", member "id" msg);
             ("result", Tool.result_to_yojson result);
           ])
  | _, Some result -> json 200 result
  | _, None -> Dream.empty `Accepted

let mcp actor entries msg =
  let entries = Adapter.tools entries in
  mcp_dispatch entries (Invoke.call actor entries) (Invoke.resume actor entries) msg

let discover req =
  match (Dream.method_ req, Dream.target req) with
  | `GET, "/openapi.json" when List.mem "http" Page.anonymous_discovery ->
      Dream.json (Reference.openapi (Registry.public (Registry.all "")))
  | `POST, "/mcp" when List.mem "mcp" Page.anonymous_discovery -> (
      let* raw = Limits.request req in
      let msg = Limits.parse raw in
      match msg with
      | `Assoc _
        when List.mem (member "method" msg)
               (List.map
                  (fun s -> `String s)
                  [ "initialize"; "notifications/initialized"; "ping"; "tools/list" ]) ->
          let deny _ _ _ _ = Lwt.return (Error (Domain.Invalid "Authentication required")) in
          let resume _ _ = Lwt.return (Invoke.Failed "Authentication required") in
          mcp_dispatch (Registry.public (Registry.all "")) deny resume msg
      | _ -> error 401 "Authentication required")
  | _ -> error 401 "Unauthorized"

let header req key =
  match Dream.headers req key with [] -> None | [ x ] -> Some x | _ -> raise (Remote.Rpc 400)

let invoke actor entries req args =
  let* result =
    Invoke.call actor entries (Dream.param req "name") args (header req "Idempotency-Key")
      (header req "X-UF-Run-At")
  in
  match result with
  | Error message -> json 422 (Domain.body message)
  | Ok (Invoke.Value body) -> json 200 body
  | Ok (Invoke.Pending receipt) ->
      let id = member "run_id" receipt |> to_string in
      let+ res = Dream.empty `Accepted in
      Dream.set_header res "Location" ("/" ^ Dream.param req "name" ^ "?run_id=" ^ Uri.pct_encode id);
      Dream.set_header res "Retry-After" "1";
      res
  | Ok (Invoke.Rejected (Some body)) -> json 422 body
  | Ok (Invoke.Rejected None) -> error ~kind:"approval_declined" 409 "Approval rejected"
  | Ok (Invoke.Failed message) -> error ~kind:"run_failed" 503 message
  | Ok (Invoke.Items seq) ->
      let wants_sse =
        match Dream.header req "accept" with
        | None -> false
        | Some v ->
            let lower = String.lowercase_ascii v in
            let needle = "text/event-stream" in
            let nlen = String.length needle and hlen = String.length lower in
            let rec find i =
              i + nlen <= hlen && (String.sub lower i nlen = needle || find (i + 1))
            in
            find 0
      in
      let headers =
        if wants_sse then
          [ ("Content-Type", "text/event-stream"); ("Cache-Control", "no-store") ]
        else [ ("Content-Type", "application/x-ndjson") ]
      in
      let emit out line =
        if String.length line > Limits.response_bytes then raise Limits.Oversize;
        let frame =
          if wants_sse then "data: " ^ String.trim line ^ "\n\n" else line
        in
        let* () = Dream.write out frame in
        Dream.flush out
      in
      Dream.stream ~headers (fun out ->
          Lwt.catch
            (fun () ->
              Lwt_unix.with_timeout (Limits.stream_deadline ()) (fun () -> seq (emit out)))
            (fun _ ->
              prerr_endline "uf: stream interrupted";
              Dream.abort_stream out (Failure "Stream interrupted");
              Lwt.return_unit))

let resume actor entries req =
  let name = Dream.param req "name" in
  match Dream.query req "run_id" with
  | None -> error 404 "Unknown route"
  | Some id -> (
      let* result = Invoke.resume actor entries name id in
      match result with
      | Invoke.Pending _ ->
          let+ res = Dream.empty `Accepted in
          Dream.set_header res "Location" ("/" ^ name ^ "?run_id=" ^ Uri.pct_encode id);
          Dream.set_header res "Retry-After" "1";
          res
      | Invoke.Value body -> json 200 body
      | Invoke.Rejected (Some body) -> json 422 body
      | Invoke.Rejected None -> error ~kind:"approval_declined" 409 "Approval rejected"
      | Invoke.Failed message -> error ~kind:"run_failed" 503 message
      | Invoke.Items _ -> error 500 "Invalid deferred stream")

let dispatch token actor req =
  let entries () = Registry.visible token actor in
  let http_entries () = Lwt.map (Registry.for_protocol Http) (entries ()) in
  match (Dream.method_ req, Dream.target req) with
  | `GET, "/openapi.json" ->
      let* visible = http_entries () in
      Dream.json (Reference.openapi visible)
  | `GET, path when String.starts_with ~prefix:"/runs/" path ->
      let* entries = http_entries () in
      let* job = Jobs.status actor entries (Dream.param req "id") in
      json 200 job
  | `GET, path when String.starts_with ~prefix:"/" path && path <> "/" ->
      let* entries = http_entries () in
      resume actor entries req
  | `POST, path -> (
      let* raw = Limits.request req in
      match Limits.parse raw with
      | `Assoc _ as args ->
          if Unix.gettimeofday () >= float_of_int actor.Auth.expires then raise (Remote.Rpc 401);
          let* entries = entries () in
          if path = "/mcp" then mcp actor entries args
          else invoke actor (Registry.for_protocol Http entries) req args
      | _ -> error 422 "Expected an object")
  | _ -> error 404 "Unknown route"

let failure = function
  | Remote.Rpc code -> error code "RPC rejected"
  | Limits.Invalid_json -> error 400 "Malformed JSON"
  | Limits.Oversize -> error 413 "Request too large"
  | Limits.Busy -> error 503 "Server busy"
  | Lwt_unix.Timeout -> error 503 "Request deadline exceeded"
  | _ -> error 500 "Execution failed"

let constant_time_equal a b =
  let la = String.length a and lb = String.length b in
  if la <> lb then false
  else
    let diff = ref 0 in
    for i = 0 to la - 1 do
      diff := !diff lor (Char.code a.[i] lxor Char.code b.[i])
    done;
    !diff = 0

let verify_hmac ~secret ~raw ~provided =
  let expected = Digestif.SHA256.(hmac_string ~key:secret raw |> to_hex) in
  let clean = String.trim provided |> String.lowercase_ascii in
  let candidate =
    if String.starts_with ~prefix:"sha256=" clean then
      String.sub clean 7 (String.length clean - 7)
    else clean
  in
  constant_time_equal expected candidate

let webhook_idempotency req =
  match header req "Idempotency-Key" with
  | Some _ as k -> k
  | None -> (
      match header req "X-Webhook-Id" with
      | Some _ as k -> k
      | None -> header req "X-GitHub-Delivery")

let try_webhook req =
  let some_err code msg = Lwt.map Option.some (error code msg) in
  if Dream.method_ req <> `POST then Lwt.return_none
  else
    let name = Dream.param req "name" in
    let entries = Registry.for_protocol Http (Registry.all "") in
    match List.find_opt (fun t -> t.Operation.name = name) entries with
    | Some ({ Operation.policy = { webhook = Some w; _ }; _ } as t) -> (
        match Sys.getenv_opt w.secret_env with
        | None -> some_err 503 "Webhook secret not configured"
        | Some s when String.trim s = "" -> some_err 503 "Webhook secret not configured"
        | Some secret -> (
            let* raw = Limits.request req in
            match header req w.header with
            | Some sig_hdr when verify_hmac ~secret ~raw ~provided:sig_hdr -> (
                match Limits.parse raw with
                | `Assoc _ as args ->
                    let actor : Auth.actor =
                      {
                        subject = "webhook:" ^ t.Operation.name;
                        scopes = t.Operation.scopes;
                        expires = int_of_float (Unix.time ()) + 60;
                      }
                    in
                    let* result =
                      Invoke.call actor [ t ] t.Operation.name args (webhook_idempotency req)
                        (header req "X-UF-Run-At")
                    in
                    let+ res =
                      match result with
                      | Error message -> json 422 (Domain.body message)
                      | Ok (Invoke.Value body) -> json 200 body
                      | Ok (Invoke.Pending receipt) ->
                          let id = member "run_id" receipt |> to_string in
                          let+ r = Dream.empty `Accepted in
                          Dream.set_header r "Location"
                            ("/" ^ t.Operation.name ^ "?run_id=" ^ Uri.pct_encode id);
                          Dream.set_header r "Retry-After" "1";
                          r
                      | Ok (Invoke.Rejected (Some body)) -> json 422 body
                      | Ok (Invoke.Rejected None) ->
                          error ~kind:"approval_declined" 409 "Approval rejected"
                      | Ok (Invoke.Failed message) -> error ~kind:"run_failed" 503 message
                      | Ok (Invoke.Items _) -> error 500 "Invalid webhook stream"
                    in
                    Some res
                | _ -> some_err 422 "Expected an object")
            | _ -> some_err 401 "Invalid webhook signature"))
    | _ -> Lwt.return_none

let bind_host () =
  match Sys.getenv_opt "UF_HOST" with
  | Some h when String.trim h <> "" -> String.trim h
  | _ -> "127.0.0.1"

let cors_origins port =
  let base =
    [ "http://127.0.0.1:" ^ string_of_int port; "http://localhost:" ^ string_of_int port ]
  in
  let extra =
    match Sys.getenv_opt "UF_CORS_ORIGINS" with
    | None -> []
    | Some s ->
        String.split_on_char ',' s |> List.map String.trim |> List.filter (( <> ) "")
  in
  base @ extra

let serve port consumers =
  ignore (Jobs.queue ());
  if consumers < 0 || consumers > 32 then invalid_arg "Consumer count must be 0..32";
  if consumers > 0 && not Page.durable then invalid_arg "Consumers require durable storage";
  Limits.start_workers ();
  let host = bind_host () in
  let allowed = cors_origins port in
  let handler req =
    match Dream.headers req "Authorization" with
    | [ s ] when String.starts_with ~prefix:"Bearer " s -> (
        let token = String.sub s 7 (String.length s - 7) in
        let* actor = Auth.verify token in
        match actor with Some scopes -> dispatch token scopes req | _ -> error 401 "Unauthorized")
    | [] -> (
        let* hooked = try_webhook req in
        match hooked with Some res -> Lwt.return res | None -> discover req)
    | _ -> error 401 "Unauthorized"
  in
  let secure req =
    let origins = Dream.headers req "Origin" in
    if List.exists (fun o -> not (List.mem o allowed)) origins then error 403 "Invalid origin"
    else if Dream.method_ req = `OPTIONS then (
      let+ res = Dream.empty `No_Content in
      (match origins with
      | [ o ] ->
          Dream.set_header res "Access-Control-Allow-Origin" o;
          Dream.set_header res "Vary" "Origin"
      | _ -> ());
      Dream.set_header res "Access-Control-Allow-Methods" "GET, POST, OPTIONS";
      Dream.set_header res "Access-Control-Allow-Headers"
        "Authorization, Content-Type, Accept, Idempotency-Key, X-UF-Run-At, traceparent";
      res)
    else
      let+ res =
        Lwt.catch
          (fun () ->
            Lwt_unix.with_timeout Limits.deadline (fun () ->
                Limits.within Limits.requests (fun () ->
                    Trace.with_parent (Dream.header req "traceparent") (fun () -> handler req))))
          failure
      in
      (match origins with
      | [ o ] ->
          Dream.set_header res "Access-Control-Allow-Origin" o;
          Dream.set_header res "Vary" "Origin"
      | _ -> ());
      Dream.set_header res "Cache-Control" "private, no-store";
      res
  in
  let port_in_use role occupied =
    Printf.sprintf
      "port %d (%s) is already in use; uf serve --port %d binds both %d (HTTP/MCP) and %d (gRPC). \
       Stop the process using port %d or choose another --port."
      occupied role port port (port + 1) occupied
  in
  let check_port role occupied =
    let socket = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
    Fun.protect
      ~finally:(fun () -> Unix.close socket)
      (fun () ->
        let addr =
          try Unix.inet_addr_of_string host with Failure _ -> Unix.inet_addr_loopback
        in
        try
          Unix.setsockopt socket Unix.SO_REUSEADDR true;
          Unix.bind socket (Unix.ADDR_INET (addr, occupied))
        with Unix.Unix_error (Unix.EADDRINUSE, _, _) -> failwith (port_in_use role occupied))
  in
  check_port "HTTP/MCP" port;
  check_port "gRPC" (port + 1);
  let endpoint_path = ".uf/endpoint.json" in
  let my_pid = Unix.getpid () in
  let write_endpoint () =
    try
      if Sys.file_exists ".uf" && Sys.is_directory ".uf" then (
        let payload =
          Yojson.Safe.to_string
            (`Assoc
               [
                 ("url", `String ("http://127.0.0.1:" ^ string_of_int port));
                 ("port", `Int port);
                 ("pid", `Int my_pid);
               ])
          ^ "\n"
        in
        let tmp = Printf.sprintf ".uf/endpoint.json.%d.tmp" my_pid in
        Out_channel.with_open_bin tmp (fun oc -> output_string oc payload);
        Sys.rename tmp endpoint_path)
    with Sys_error _ | Unix.Unix_error _ -> ()
  in
  let remove_endpoint () =
    try
      if Sys.file_exists endpoint_path then (
        let belongs =
          try
            let doc = Yojson.Safe.from_file endpoint_path in
            member "pid" doc = `Int my_pid
          with _ -> true
        in
        if belongs then Unix.unlink endpoint_path)
    with Sys_error _ | Unix.Unix_error _ -> ()
  in
  let run stopped =
    let abort, wake_abort = Lwt.wait () in
    let stop_all = Lwt.pick [ Lwt.protected stopped; Lwt.protected abort ] in
    let fail_early exn =
      if Lwt.is_sleeping abort then Lwt.wakeup_later wake_abort ();
      Lwt.fail exn
    in
    let web =
      Lwt.catch
        (fun () ->
          Dream.serve ~stop:stop_all ~interface:host ~port
          @@ Dream.router
               [
                 Dream.get "/health" (fun _ ->
                     json 200 (`Assoc [ ("status", `String "ok"); ("build", `String Page.build) ]));
                 Dream.get "/docs" (fun _ -> Dream.html Page.html);
                 Dream.get "/openapi.json" secure;
                 Dream.options "/openapi.json" secure;
                 Dream.get "/runs/:id" secure;
                 Dream.get "/:name" secure;
                 Dream.post "/:name" secure;
                 Dream.options "/:name" secure;
               ])
        (function
          | Unix.Unix_error (Unix.EADDRINUSE, _, _) ->
              fail_early (Failure (port_in_use "HTTP/MCP" port))
          | exn -> fail_early exn)
    in
    let grpc =
      Lwt.catch
        (fun () -> Grpc_server.serve (port + 1))
        (function
          | Unix.Unix_error (Unix.EADDRINUSE, _, _) ->
              fail_early (Failure (port_in_use "gRPC" (port + 1)))
          | exn -> fail_early exn)
    in
    let workers = Jobs.consumers ~size:consumers ~stopped:stop_all in
    let drain =
      let* () = stopped in
      Lwt.pick [ Lwt.protected workers; Lwt_unix.sleep 35. ]
    in
    Lwt.pick
      [
        (let* () = Lwt.join [ web; grpc; workers ] in
         Lwt.return_unit);
        drain;
      ]
  in
  write_endpoint ();
  Fun.protect ~finally:remove_endpoint (fun () ->
      Lwt_main.run (Lwt.finalize (fun () -> Poll.with_stop run) Trace.flush))

let () =
  try
    Option.iter
      (fun expected ->
        if Registry.snapshot (Registry.all "") <> expected then
          failwith "Resolved policies differ from build. Use deterministic policies and rebuild.")
      Frozen.expected;
    match Sys.argv with
    | [| _; "build" |] -> export ()
    | [| _; "event-manifest" |] -> Local.print (Subscriptions.manifest ())
    | [| _; "serve"; port |] -> serve (int_of_string port) 0
    | [| _; "serve"; port; consumers |] -> serve (int_of_string port) (int_of_string consumers)
    | argv -> Local.run argv
  with Failure message | Invalid_argument message ->
    prerr_endline ("uf: " ^ message);
    exit 1
