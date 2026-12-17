open Mcp_kit
open Lwt.Syntax
open Yojson.Safe.Util

let json code body = Dream.json ~code (Yojson.Safe.to_string body)
let error code message = json code (`Assoc [ ("error", `String message) ])
let registry token pending = Functions.functions @ Mounted.functions token pending
let tools entries = List.map snd entries

let export () =
  let entries = registry "" (ref None) in
  let names = List.map (fun (_, t) -> Tool.name t) entries in
  if names = [] || List.sort_uniq compare names <> List.sort compare names then
    failwith "Empty or duplicate function";
  List.iter
    (fun (scope, _) -> if scope = "" || String.contains scope ' ' then failwith "Invalid scope")
    entries;
  print_endline (Reference.openapi entries);
  print_endline (Yojson.Safe.to_string (`List (List.map Tool.to_yojson (tools entries))));
  print_endline (Yojson.Safe.to_string (`String Reference.docs))

let mcp pending entries msg =
  let server = Server.create ~name:"uf" ~version:"0.1.0" () in
  let server = Result.get_ok (Server.add_tools server (tools entries)) in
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

let invoke pending entries name args =
  match List.find_opt (fun (_, t) -> Tool.name t = name) entries with
  | None -> error 403 "Forbidden"
  | Some (_, tool) -> (
      let checked = Tool.call_checked tool args in
      let* result =
        match !pending with
        | None -> Lwt.return checked
        | Some run ->
            let+ result = run () in
            Ok result
      in
      match result with
      | Ok { is_error = false; structured_content = Some value; _ } -> json 200 value
      | Ok { is_error = true; content = Text message :: _; _ } -> error 422 message
      | _ -> error 422 "Invalid arguments")

let visible token scopes pending =
  let* grants =
    match Mounted.base with
    | "" -> Lwt.return_none
    | url ->
        let+ doc = Remote.call url token "capabilities" (`Assoc []) in
        Some doc
  in
  let allowed (scope, t) =
    List.mem scope scopes
    && match grants with None -> true | Some doc -> member (Tool.name t) doc = `String scope
  in
  Lwt.return (List.filter allowed (registry token pending))

let dispatch token scopes req =
  let pending = ref None in
  let* entries = visible token scopes pending in
  match (Dream.method_ req, Dream.target req) with
  | `GET, "/openapi.json" -> Dream.json (Reference.openapi entries)
  | `POST, path -> (
      let* raw = Dream.body req in
      match Yojson.Safe.from_string raw with
      | exception Yojson.Json_error _ -> error 400 "Malformed JSON"
      | `Assoc _ as args when path = "/mcp" -> mcp pending entries args
      | `Assoc _ as args -> invoke pending entries (Dream.param req "name") args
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
         Dream.get "/docs" (fun _ -> Dream.html Reference.docs);
         Dream.get "/openapi.json" secure;
         Dream.post "/:name" secure;
       ]

let () =
  match Sys.argv with
  | [| _; "build" |] -> export ()
  | [| _; "serve"; port |] -> serve (int_of_string port)
  | _ -> failwith "Use uf build or uf serve"
