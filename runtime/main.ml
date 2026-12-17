open Mcp_kit
open Lwt.Syntax
open Yojson.Safe.Util

let json code body = Dream.json ~code (Yojson.Safe.to_string body)
let error code message = json code (`Assoc [ ("error", `String message) ])
let registry token = Functions.uf_exports @ Mounted.functions token

let export () =
  let open Operation in
  let entries = registry "" in
  let names = List.map (fun t -> t.name) entries in
  if names = [] || List.sort_uniq compare names <> List.sort compare names then
    failwith "Empty registry or duplicate operation_id";
  List.iter
    (fun t ->
      if String.trim t.group = "" then failwith "Expected a nonempty group";
      if String.trim t.description = "" || t.scope = "" || String.contains t.scope ' ' then
        failwith "Expected a description and one scope")
    entries;
  let emit doc = print_endline (Yojson.Safe.to_string doc) in
  emit (`List (List.map describe entries));
  print_endline (Reference.openapi entries);
  emit (`List (Adapter.describe entries))

let mcp entries msg =
  let pending = ref None in
  let server = Server.create ~name:"uf" ~version:"0.3.0" () in
  let server = Result.get_ok (Server.add_tools server (List.map (Adapter.tool pending) entries)) in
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

let invoke entries name args =
  match List.find_opt (fun t -> t.Operation.name = name) entries with
  | None -> error 403 "Forbidden"
  | Some t -> (
      let* result = Operation.invoke t args in
      match result with Ok value -> json 200 value | Error message -> error 422 message)

let visible token scopes =
  let* grants =
    match Mounted.base with
    | "" -> Lwt.return_none
    | url ->
        let+ doc = Remote.call url token "capabilities" (`Assoc []) in
        Some doc
  in
  let allowed (t : Operation.t) =
    let scope = t.scope in
    List.mem scope scopes
    && match grants with None -> true | Some doc -> member t.name doc = `String scope
  in
  Lwt.return (List.filter allowed (registry token))

let dispatch token scopes req =
  let* entries = visible token scopes in
  match (Dream.method_ req, Dream.target req) with
  | `GET, "/openapi.json" -> Dream.json (Reference.openapi entries)
  | `POST, path -> (
      let* raw = Dream.body req in
      match Yojson.Safe.from_string raw with
      | exception Yojson.Json_error _ -> error 400 "Malformed JSON"
      | `Assoc _ as args when path = "/mcp" -> mcp entries args
      | `Assoc _ as args -> invoke entries (Dream.param req "name") args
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
         Dream.post "/:name" secure;
       ]

let () =
  match Sys.argv with
  | [| _; "build" |] -> export ()
  | [| _; "serve"; port |] -> serve (int_of_string port)
  | _ -> failwith "Use uf build or uf serve"
