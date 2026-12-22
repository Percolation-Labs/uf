open Lwt.Syntax

exception Rpc of int

let unreachable = ref None
let unreachable_url () = !unreachable

let call base token name args =
  unreachable := None;
  let headers =
    Cohttp.Header.of_list
      [ ("Authorization", "Bearer " ^ token); ("Content-Type", "application/json") ]
  in
  let body = Cohttp_lwt.Body.of_string (Yojson.Safe.to_string args) in
  let send () =
    Lwt_unix.with_timeout 5. (fun () ->
        let* r, body =
          Cohttp_lwt_unix.Client.post ~headers ~body (Uri.of_string (base ^ "/rpc/" ^ name))
        in
        let+ raw = Limits.response body in
        match Cohttp.Response.status r |> Cohttp.Code.code_of_status with
        | 200 -> Yojson.Safe.from_string raw
        | (400 | 401 | 403 | 404 | 409 | 422) as status -> raise (Rpc status)
        | 503 ->
            unreachable := Some base;
            raise (Rpc 503)
        | status when status >= 500 ->
            unreachable := Some base;
            raise (Rpc 502)
        | _ -> raise (Rpc 502))
  in
  Lwt.catch send (function
    | Lwt_unix.Timeout ->
        unreachable := Some base;
        Lwt.fail (Rpc 504)
    | Cohttp_lwt.Connection.Retry | Failure _ | Unix.Unix_error _ | End_of_file | Sys_error _ ->
        unreachable := Some base;
        Lwt.fail (Rpc 502)
    | Yojson.Json_error _ | Limits.Oversize -> Lwt.fail (Rpc 502)
    | exn -> Lwt.fail exn)

let service base name fields =
  let key = Jose.Jwk.make_oct (Sys.getenv "UF_SECRET") in
  let header = { (Jose.Header.make_header ~typ:"JWT" key) with kid = None } in
  let claims =
    `Assoc
      [
        ("role", `String "uf_service");
        ("aud", `String "uf");
        ("iss", `String "uf-local");
        ("exp", `Int (int_of_float (Unix.gettimeofday ()) + 30));
      ]
  in
  match Jose.Jwt.sign ~header ~payload:claims key with
  | Error _ -> raise (Rpc 503)
  | Ok jwt -> call base (Jose.Jwt.to_string jwt) ("uf_" ^ name) (`Assoc fields)
