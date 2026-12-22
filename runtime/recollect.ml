open Lwt.Syntax

let ( let*? ) = Result.bind
let invalid message = Error ("Recollect: " ^ message)
let controls s = String.exists (fun c -> Char.code c < 32 || Char.code c = 127) s
let text value = String.trim value <> "" && not (controls value)

let rec canonical = function
  | `Assoc fields ->
      `Assoc
        (List.sort
           (fun (a, _) (b, _) -> String.compare a b)
           (List.map (fun (k, v) -> (k, canonical v)) fields))
  | `List values -> `List (List.map canonical values)
  | value -> value

let encoded value =
  let raw = Yojson.Safe.to_string value in
  if String.length raw > Limits.request_bytes then invalid "record exceeds request limit"
  else Ok (Yojson.Safe.to_string (canonical (Limits.parse raw)))

let environment name =
  match Sys.getenv_opt name with
  | Some value when text value -> Ok value
  | _ -> invalid (name ^ " must be configured")

let endpoint value =
  let uri = Uri.of_string value in
  let scheme = Uri.scheme uri and host = Uri.host uri in
  if
    (not (List.mem scheme [ Some "http"; Some "https" ]))
    || Option.fold ~none:true ~some:(fun h -> not (text h)) host
    || Uri.userinfo uri <> None
    || Uri.query uri <> []
    || Uri.fragment uri <> None
    || Option.fold ~none:false ~some:(fun p -> p < 1 || p > 65535) (Uri.port uri)
  then invalid "UF_RECOLLECT_URL must be an HTTP(S) base URL without credentials, query or fragment"
  else
    let path = Uri.path uri in
    let rec trim n = if n > 0 && path.[n - 1] = '/' then trim (n - 1) else n in
    Ok (Uri.with_path uri (String.sub path 0 (trim (String.length path)) ^ "/v1/append"))

let settings () =
  let*? base = environment "UF_RECOLLECT_URL" in
  let*? namespace = environment "UF_RECOLLECT_NAMESPACE" in
  let*? uri = endpoint base in
  let*? auth =
    match Sys.getenv_opt "UF_RECOLLECT_TOKEN" with
    | None | Some "" -> Ok []
    | Some value when text value && not (String.contains value ' ') ->
        Ok [ ("Authorization", "Bearer " ^ value) ]
    | Some _ -> invalid "UF_RECOLLECT_TOKEN is invalid"
  in
  let trace =
    match Trace.propagation () with None -> [] | Some value -> [ ("traceparent", value) ]
  in
  Ok
    (uri, namespace, Cohttp.Header.of_list (("Content-Type", "application/json") :: (auth @ trace)))

let delivery topic =
  match Topic_delivery.current () with
  | None -> invalid "a durable topic delivery is required"
  | Some context ->
      let expected = Topic.descriptor topic in
      let actual = context.Topic_delivery.topic in
      if
        expected.name <> actual.name
        || expected.version <> actual.version
        || canonical expected.schema <> canonical actual.schema
      then invalid "topic descriptor does not match this delivery"
      else if not (text context.event_id && text context.subscription) then
        invalid "delivery identity is invalid"
      else Ok context

let identity prefix parts =
  prefix ^ Yojson.Safe.to_string (`List (List.map (fun s -> `String s) parts))

let request namespace context entity_type topic key valid_from valid_to value =
  let subscription = context.Topic_delivery.subscription in
  let request_id = identity "uf-recollect:v1:" [ namespace; subscription; context.event_id ] in
  let author = identity "uf-subscription:v1:" [ namespace; subscription ] in
  let descriptor = Topic.descriptor topic in
  let schema = Printf.sprintf "uf.topic:%s@%d" descriptor.name descriptor.version in
  let entity_type = Option.value ~default:descriptor.name entity_type in
  let key = key value and first = valid_from value and last = valid_to value in
  if not (text entity_type && text key) then invalid "entity type and key must be nonempty text"
  else if Option.fold ~none:false ~some:(fun last -> last <= first) last then
    invalid "valid_to must be greater than valid_from"
  else
    let*? payload = encoded (Topic.encode topic value) in
    let integer n = `Intlit (Int64.to_string n) in
    let fields =
      [
        ("request_id", `String request_id);
        ("schema", `String schema);
        ("author", `String author);
        ("entity_type", `String entity_type);
        ("key", `String key);
        ("valid_from_ms", integer first);
        ("valid_to_ms", Option.fold ~none:`Null ~some:integer last);
        ("payload", `String payload);
      ]
    in
    let*? body = encoded (`Assoc fields) in
    Ok (request_id, body)

let int64 = function
  | `Int n -> Some (Int64.of_int n)
  | `Intlit s -> Int64.of_string_opt s
  | _ -> None

let receipt request_id raw =
  let json = Limits.parse raw in
  let field name = Yojson.Safe.Util.member name json in
  let nonempty name = match field name with `String s -> text s | _ -> false in
  let positive name = Option.fold ~none:false ~some:(fun n -> n > 0L) (int64 (field name)) in
  field "outcome" = `String "committed"
  && field "request_id" = `String request_id
  && nonempty "lineage" && nonempty "stream"
  && List.for_all positive [ "epoch"; "lsn"; "rev" ]
  && Option.is_some (int64 (field "commit_ts_ms"))
  && match field "deduplicated" with `Bool _ -> true | _ -> false

let send uri headers request_id body =
  let call () =
    Lwt_unix.with_timeout 5. (fun () ->
        let* response, body =
          Cohttp_lwt_unix.Client.post ~headers ~body:(Cohttp_lwt.Body.of_string body) uri
        in
        let+ raw = Limits.response body in
        let status = Cohttp.Code.code_of_status (Cohttp.Response.status response) in
        if status = 200 then if receipt request_id raw then Ok () else raise (Remote.Rpc 502)
        else if status = 408 then raise (Remote.Rpc 504)
        else if status = 429 || status >= 500 then raise (Remote.Rpc 503)
        else invalid (Printf.sprintf "destination rejected delivery (HTTP %d)" status))
  in
  Lwt.catch call (function
    | Lwt_unix.Timeout -> Lwt.fail (Remote.Rpc 504)
    | Cohttp_lwt.Connection.Retry | Failure _ | Unix.Unix_error _ | End_of_file | Sys_error _
    | Yojson.Json_error _ | Yojson.Safe.Util.Type_error _ | Limits.Oversize | Limits.Invalid_json ->
        Lwt.fail (Remote.Rpc 502)
    | exn -> Lwt.fail exn)

let record ?entity_type ?(valid_to = fun _ -> None) topic ~key ~valid_from value =
  let prepared =
    try
      let*? context = delivery topic in
      let*? uri, namespace, headers = settings () in
      let*? request_id, body =
        request namespace context entity_type topic key valid_from valid_to value
      in
      Ok (uri, headers, request_id, body)
    with
    | Invalid_argument _ | Failure _ | Yojson.Json_error _ | Limits.Invalid_json
    | Yojson.Safe.Util.Type_error _
    ->
      invalid "invalid configuration, mapping or encoded payload"
  in
  match prepared with
  | Error error -> Lwt.return (Error error)
  | Ok (uri, headers, request_id, body) -> send uri headers request_id body
