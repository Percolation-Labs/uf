open Lwt.Syntax
open Yojson.Safe.Util

let select prompt entries =
  let url = Sys.getenv "UF_MODEL_URL" in
  let uri = Uri.of_string url in
  if Uri.scheme uri <> Some "http" || Uri.host uri <> Some "127.0.0.1" then
    invalid_arg "Use a loopback chat completions URL";
  let describe (t : Operation.t) =
    `Assoc
      [
        ("type", `String "function");
        ( "function",
          `Assoc
            [
              ("name", `String t.name);
              ("description", `String t.description);
              ("parameters", t.input);
            ] );
      ]
  in
  let data =
    `Assoc
      [
        ("model", `String (Option.value (Sys.getenv_opt "UF_MODEL") ~default:"local"));
        ("tools", `List (List.map describe entries));
        ("tool_choice", `String "required");
        ("messages", `List [ `Assoc [ ("role", `String "user"); ("content", `String prompt) ] ]);
      ]
  in
  let headers = Cohttp.Header.of_list [ ("Content-Type", "application/json") ] in
  let body = Cohttp_lwt.Body.of_string (Yojson.Safe.to_string data) in
  let* response, body = Cohttp_lwt_unix.Client.post ~headers ~body uri in
  let+ raw = Cohttp_lwt.Body.to_string body in
  if Cohttp.Response.status response <> `OK then raise (Remote.Rpc 502);
  let calls =
    Yojson.Safe.from_string raw |> member "choices" |> index 0 |> member "message"
    |> member "tool_calls" |> to_list
  in
  match calls with
  | [ call ] ->
      let fn = member "function" call in
      (member "name" fn |> to_string, member "arguments" fn |> to_string |> Yojson.Safe.from_string)
  | _ -> raise (Remote.Rpc 422)

let run token actor prompt =
  let allowed () =
    let+ entries = Registry.visible token actor in
    List.filter (fun t -> t.Operation.policy.agent) entries
  in
  let* offered = allowed () in
  if offered = [] then raise (Remote.Rpc 403);
  let* name, args = Lwt_unix.with_timeout 30. (fun () -> select prompt offered) in
  if
    (not (List.exists (fun t -> t.Operation.name = name) offered))
    || Unix.gettimeofday () >= float_of_int actor.Auth.expires
  then raise (Remote.Rpc 403);
  let* current = allowed () in
  Invoke.call actor current name args None None
