open Mcp_kit
open Lwt.Syntax
open Yojson.Safe.Util

let json code body = Dream.json ~code (Yojson.Safe.to_string body)
let error code message = json code (`Assoc [ ("error", `String message) ])

let export () =
  let all = Registry.all "" in
  Registry.validate all;
  let entries = Registry.public all in
  let emit doc = print_endline (Yojson.Safe.to_string doc) in
  emit (`List (List.map Operation.describe entries));
  print_endline (Reference.openapi entries);
  emit (`List (Adapter.describe entries))

let mcp actor entries msg =
  let pending = ref None in
  let server = Server.create ~name:"uf" ~version:"0.4.0" () in
  let server =
    Result.get_ok
      (Server.add_tools server
         (List.map
            (Adapter.tool pending (Invoke.call actor (Adapter.tools entries)))
            (Adapter.tools entries)))
  in
  let frame = Server.dispatch_http_json server msg in
  match (!pending, frame) with
  | Some run, Some _ ->
      let* result = Lwt.catch run (fun _ -> Lwt.return (Tool.error_text "RPC failed")) in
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
  | Error message -> error 422 message
  | Ok (Invoke.Value (code, body)) -> json code body
  | Ok (Invoke.Items seq) ->
      Dream.stream
        ~headers:[ ("Content-Type", "application/x-ndjson") ]
        (fun out ->
          Invoke.write
            (fun line ->
              let* () = Dream.write out line in
              Dream.flush out)
            seq)

let dispatch token actor req =
  let* entries = Registry.visible token actor in
  match (Dream.method_ req, Dream.target req) with
  | `GET, "/openapi.json" -> Dream.json (Reference.openapi entries)
  | `GET, path when String.starts_with ~prefix:"/runs/" path ->
      let* job = Jobs.status actor entries (Dream.param req "id") in
      json 200 job
  | `POST, path -> (
      let* raw = Dream.body req in
      match Yojson.Safe.from_string raw with
      | exception Yojson.Json_error _ -> error 400 "Malformed JSON"
      | `Assoc _ as args when path = "/mcp" -> mcp actor entries args
      | `Assoc _ as args -> invoke actor entries req args
      | _ -> error 422 "Expected an object")
  | _ -> error 404 "Unknown route"

let serve port =
  let verify = Auth.jwt ~secret:(Sys.getenv "UF_SECRET") ~issuer:"uf-local" ~audience:"uf" in
  let handler req =
    match Dream.headers req "Authorization" with
    | [ s ] when String.starts_with ~prefix:"Bearer " s -> (
        let token = String.sub s 7 (String.length s - 7) in
        match verify token with
        | Some scopes -> dispatch token scopes req
        | _ -> error 401 "Unauthorized")
    | _ -> error 401 "Unauthorized"
  in
  let secure req =
    let origin = "http://127.0.0.1:" ^ string_of_int port in
    if List.exists (( <> ) origin) (Dream.headers req "Origin") then error 403 "Invalid origin"
    else
      let+ res =
        Lwt.catch
          (fun () -> handler req)
          (function
            | Remote.Rpc code -> error code "RPC rejected" | _ -> error 502 "Service unavailable")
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
  match Sys.argv with
  | [| _; "build" |] -> export ()
  | [| _; "serve"; port |] -> serve (int_of_string port)
  | argv -> Local.run argv
