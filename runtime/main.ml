open Mcp_kit
open Lwt.Syntax
open Yojson.Safe.Util

let json code body =
  let raw = Yojson.Safe.to_string body in
  if String.length raw > Limits.response_bytes then raise (Remote.Rpc 500);
  Dream.json ~code raw

let error code message = json code (`Assoc [ ("error", `String message) ])

let export () =
  let all = Registry.all "" in
  Registry.validate all;
  let entries = Registry.public all in
  let emit doc = print_endline (Yojson.Safe.to_string doc) in
  emit (`List (List.map Operation.describe entries));
  print_endline (Reference.openapi entries);
  emit (`List (Adapter.describe entries));
  print_endline (Registry.snapshot all)

let mcp actor entries msg =
  let pending = ref None in
  let server = Server.create ~name:"uf" ~version:"0.5.0" () in
  let status_tool =
    Tool.make ~description:"Read the state and result of a durable or workflow run by its run_id. Use after the immediate receipt; do not resubmit the operation."
      ~input_schema:(`Assoc [
        ("type", `String "object");
        ("properties", `Assoc [ ("run_id", `Assoc [ ("type", `String "string"); ("minLength", `Int 1) ]) ]);
        ("required", `List [`String "run_id"]);
        ("additionalProperties", `Bool false)
      ]) "uf_status" (fun input ->
        let id = member "run_id" input |> to_string in
        pending := Some (fun () ->
          let+ result = Jobs.status actor entries id in
          Tool.text (Yojson.Safe.to_string result));
        Error "deferred")
  in
  let server =
    Result.get_ok
      (Server.add_tools server
         (List.map
            (Adapter.tool pending (Invoke.call actor (Adapter.tools entries)))
            (Adapter.tools entries)
          @ if List.exists (fun (t : Operation.t) -> Policy.deferred t.policy) entries then [status_tool] else []))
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

let header req key =
  match Dream.headers req key with [] -> None | [ x ] -> Some x | _ -> raise (Remote.Rpc 400)

let invoke actor entries req args =
  let* result =
    Invoke.call actor entries (Dream.param req "name") args (header req "Idempotency-Key")
      (header req "X-UF-Run-At")
  in
  match result with
  | Error message -> json 422 (Domain.body message)
  | Ok (Invoke.Value (code, body)) -> json code body
  | Ok (Invoke.Items seq) ->
      let emit out line =
        if String.length line > Limits.response_bytes then raise Limits.Oversize;
        let* () = Dream.write out line in
        Dream.flush out
      in
      Dream.stream
        ~headers:[ ("Content-Type", "application/x-ndjson") ]
        (fun out ->
          Lwt.catch
            (fun () -> Lwt_unix.with_timeout Limits.deadline (fun () -> seq (emit out)))
            (fun _ ->
              prerr_endline "uf: stream interrupted";
              Dream.abort_stream out (Failure "Stream interrupted");
              Lwt.return_unit))

let dispatch token actor req =
  let entries () = Registry.visible token actor in
  match (Dream.method_ req, Dream.target req) with
  | `GET, "/openapi.json" ->
      let* visible = entries () in
      Dream.json (Reference.openapi visible)
  | `GET, path when String.starts_with ~prefix:"/runs/" path ->
      let* entries = entries () in
      let* job = Jobs.status actor entries (Dream.param req "id") in
      json 200 job
  | `POST, path -> (
      let* raw = Limits.request req in
      match Limits.parse raw with
      | `Assoc _ as args ->
          if Unix.gettimeofday () >= float_of_int actor.Auth.expires then raise (Remote.Rpc 401);
          let* entries = entries () in
          if path = "/mcp" then mcp actor entries args else invoke actor entries req args
      | _ -> error 422 "Expected an object")
  | _ -> error 404 "Unknown route"

let failure = function
  | Remote.Rpc code -> error code "RPC rejected"
  | Limits.Invalid_json -> error 400 "Malformed JSON"
  | Limits.Oversize -> error 413 "Request too large"
  | Limits.Busy -> error 503 "Server busy"
  | Lwt_unix.Timeout -> error 503 "Request deadline exceeded"
  | _ -> error 500 "Execution failed"

let serve port =
  Limits.serving := true;
  Lwt_preemptive.init 0 (Limits.slots.capacity + Limits.pulls.capacity) prerr_endline;
  let handler req =
    match Dream.headers req "Authorization" with
    | [ s ] when String.starts_with ~prefix:"Bearer " s -> (
        let token = String.sub s 7 (String.length s - 7) in
        let* actor = Auth.verify token in
        match actor with Some scopes -> dispatch token scopes req | _ -> error 401 "Unauthorized")
    | _ -> error 401 "Unauthorized"
  in
  let secure req =
    let origin = "http://127.0.0.1:" ^ string_of_int port in
    if List.exists (( <> ) origin) (Dream.headers req "Origin") then error 403 "Invalid origin"
    else
      let+ res =
        Lwt.catch
          (fun () ->
            Lwt_unix.with_timeout Limits.deadline (fun () ->
                Limits.within Limits.requests (fun () -> handler req)))
          failure
      in
      Dream.set_header res "Cache-Control" "private, no-store";
      res
  in
  Dream.run ~interface:"127.0.0.1" ~port
  @@ Dream.router
       [
         Dream.get "/docs" (fun _ -> Dream.html Page.html);
         Dream.get "/openapi.json" secure;
         Dream.get "/runs/:id" secure;
         Dream.post "/:name" secure;
       ]

let () =
  Option.iter
    (fun expected ->
      if Registry.snapshot (Registry.all "") <> expected then
        failwith "Resolved policies differ from build. Use deterministic policies and rebuild.")
    Frozen.expected;
  match Sys.argv with
  | [| _; "build" |] -> export ()
  | [| _; "serve"; port |] -> serve (int_of_string port)
  | argv -> Local.run argv
