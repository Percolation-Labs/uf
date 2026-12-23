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

module Log = struct
  type 'a t = {
    name : string;
    version : int;
    encode : 'a -> Yojson.Safe.t;
    decode : Yojson.Safe.t -> ('a, string) result;
  }

  type receipt = {
    lineage : string;
    stream : string;
    epoch : int64;
    lsn : int64;
    rev : int64;
    commit_ts_ms : int64;
    deduplicated : bool;
  }

  type 'a entry = {
    key : string;
    position : int;
    rev : int64;
    lsn : int64;
    commit_ts_ms : int64;
    valid_from_ms : int64;
    valid_to_ms : int64 option;
    author : string;
    value : 'a;
  }

  type ref_edge = {
    edge_kind : string;
    target_type : string;
    target_key : string;
    target_rev : int64 option;
  }

  type error = Conflict of string | Failed of string

  type item = {
    schema_name : string;
    schema_version : int;
    key : string;
    request_id : string option;
    expected_rev : int64 option;
    expected_lsn : int64 option;
    valid_from_ms : int64 option;
    valid_to_ms : int64 option;
    refs : ref_edge list;
    payload_json : Yojson.Safe.t;
  }

  let fail_err msg = Error (Failed msg)
  let failed_str = function Ok v -> Ok v | Error msg -> Error (Failed msg)

  let define ~name ~version ~encode ~decode () =
    if not (text name) then invalid_arg "Recollect.Log.define: name must be nonempty text";
    if version < 1 then invalid_arg "Recollect.Log.define: version must be positive";
    { name; version; encode; decode }

  let pack ?request_id ?expected_rev ?expected_lsn ?valid_from_ms ?valid_to_ms ?(refs = []) t ~key
      value =
    {
      schema_name = t.name;
      schema_version = t.version;
      key;
      request_id;
      expected_rev;
      expected_lsn;
      valid_from_ms;
      valid_to_ms;
      refs;
      payload_json = t.encode value;
    }

  let now_ms () = Int64.of_float (Unix.gettimeofday () *. 1000.)

  let instance_nonce =
    lazy
      (try
         In_channel.with_open_bin "/dev/urandom" (fun ic ->
             String.init 8 (fun _ -> input_char ic)
             |> String.to_seq
             |> Seq.map (fun c -> Printf.sprintf "%02x" (Char.code c))
             |> List.of_seq |> String.concat "")
       with _ -> Printf.sprintf "%d" (Unix.getpid ()))

  let request_counter = Atomic.make 1

  let fresh_request_id () =
    let seq = Atomic.fetch_and_add request_counter 1 in
    Printf.sprintf "uf-log:%s:%Ld:%d" (Lazy.force instance_nonce) (now_ms ()) seq

  let base_uri () =
    let*? raw = environment "UF_RECOLLECT_URL" in
    let uri = Uri.of_string raw in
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
      Ok (Uri.with_path uri (String.sub path 0 (trim (String.length path))))

  let endpoint_uri ~path ?(query = []) () =
    let*? base = base_uri () in
    let uri = Uri.with_path base (Uri.path base ^ path) in
    Ok (if query = [] then uri else Uri.add_query_params' uri query)

  let make_headers ~content_type () =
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
    let ct = if content_type then [ ("Content-Type", "application/json") ] else [] in
    Ok (Cohttp.Header.of_list (ct @ auth @ trace))

  let default_author () =
    match Auth.subject () with
    | Some s when text s -> s
    | _ -> (
        match Sys.getenv_opt "UF_RECOLLECT_NAMESPACE" with
        | Some s when text s -> s
        | _ -> "local")

  let parse_receipt request_id raw =
    let json = Limits.parse raw in
    let field name = Yojson.Safe.Util.member name json in
    let req_text name = match field name with `String s when text s -> Some s | _ -> None in
    let req_pos name =
      match int64 (field name) with Some n when n > 0L -> Some n | _ -> None
    in
    match
      ( field "outcome",
        field "request_id",
        req_text "lineage",
        req_text "stream",
        req_pos "epoch",
        req_pos "lsn",
        req_pos "rev",
        int64 (field "commit_ts_ms"),
        field "deduplicated" )
    with
    | ( `String "committed",
        `String echoed_id,
        Some lineage,
        Some stream,
        Some epoch,
        Some lsn,
        Some rev,
        Some commit_ts_ms,
        `Bool deduplicated )
      when echoed_id = request_id ->
        Ok { lineage; stream; epoch; lsn; rev; commit_ts_ms; deduplicated }
    | _ -> invalid "malformed commit receipt"

  let parse_conflict_message raw =
    try
      let json = Limits.parse raw in
      match Yojson.Safe.Util.member "error" json with
      | `String s when text s ->
          if String.length s > 512 then String.sub s 0 512 else s
      | _ -> "conflict"
    with _ -> "conflict"

  let encode_ref (r : ref_edge) =
    if not (text r.edge_kind && text r.target_type && text r.target_key) then
      invalid "ref_edge fields must be nonempty text"
    else
      let integer n = `Intlit (Int64.to_string n) in
      Ok
        (`Assoc
           [
             ("edge_kind", `String r.edge_kind);
             ("target_type", `String r.target_type);
             ("target_key", `String r.target_key);
             ("target_rev", Option.fold ~none:`Null ~some:integer r.target_rev);
           ])

  let encode_refs refs =
    let rec loop acc = function
      | [] -> Ok (List.rev acc)
      | r :: rest ->
          let*? item = encode_ref r in
          loop (item :: acc) rest
    in
    loop [] refs

  let append ?request_id ?expected_rev ?expected_lsn ?valid_from_ms ?valid_to_ms ?(refs = []) t
      ~key value =
    let prepared =
      try
        let*? uri = endpoint_uri ~path:"/v1/append" () in
        let*? headers = make_headers ~content_type:true () in
        let*? () =
          if not (text key) then invalid "key must be nonempty text" else Ok ()
        in
        let*? req_id =
          match request_id with
          | None -> Ok (fresh_request_id ())
          | Some s when text s -> Ok s
          | Some _ -> invalid "request_id must be nonempty text"
        in
        let first = Option.value valid_from_ms ~default:(now_ms ()) in
        let*? () =
          if Option.fold ~none:false ~some:(fun last -> last <= first) valid_to_ms then
            invalid "valid_to_ms must be greater than valid_from_ms"
          else Ok ()
        in
        let*? encoded_refs = encode_refs refs in
        let*? payload = encoded (t.encode value) in
        let integer n = `Intlit (Int64.to_string n) in
        let schema = Printf.sprintf "uf.log:%s@%d" t.name t.version in
        let author = default_author () in
        let fields =
          [
            ("request_id", `String req_id);
            ("schema", `String schema);
            ("author", `String author);
            ("entity_type", `String t.name);
            ("key", `String key);
            ("valid_from_ms", integer first);
            ("valid_to_ms", Option.fold ~none:`Null ~some:integer valid_to_ms);
            ("payload", `String payload);
          ]
          @ (match expected_rev with None -> [] | Some r -> [ ("expected_rev", integer r) ])
          @ (match expected_lsn with None -> [] | Some l -> [ ("expected_lsn", integer l) ])
          @ if encoded_refs = [] then [] else [ ("refs", `List encoded_refs) ]
        in
        let*? body = encoded (`Assoc fields) in
        Ok (uri, headers, req_id, body)
      with
      | Invalid_argument _ | Failure _ | Yojson.Json_error _ | Limits.Invalid_json
      | Yojson.Safe.Util.Type_error _ ->
          invalid "invalid configuration or encoded payload"
    in
    match failed_str prepared with
    | Error _ as err -> Lwt.return err
    | Ok (uri, headers, req_id, body) ->
        Lwt.catch
          (fun () ->
            Lwt_unix.with_timeout 5. (fun () ->
                let* response, resp_body =
                  Cohttp_lwt_unix.Client.post ~headers
                    ~body:(Cohttp_lwt.Body.of_string body) uri
                in
                let+ raw = Limits.response resp_body in
                let status = Cohttp.Code.code_of_status (Cohttp.Response.status response) in
                if status = 200 then failed_str (parse_receipt req_id raw)
                else if status = 409 then Error (Conflict (parse_conflict_message raw))
                else fail_err (Printf.sprintf "Recollect: append failed (HTTP %d)" status)))
          (function
            | Lwt_unix.Timeout -> Lwt.return (fail_err "Recollect: request timed out")
            | Limits.Oversize -> Lwt.return (fail_err "Recollect: response exceeded size limit")
            | Limits.Invalid_json | Yojson.Json_error _ | Yojson.Safe.Util.Type_error _ ->
                Lwt.return (fail_err "Recollect: malformed response")
            | _ -> Lwt.return (fail_err "Recollect: connection failed"))

  let get_json ~path ~query =
    let prepared =
      let*? uri = endpoint_uri ~path ~query () in
      let*? headers = make_headers ~content_type:false () in
      Ok (uri, headers)
    in
    match prepared with
    | Error _ as err -> Lwt.return err
    | Ok (uri, headers) ->
        Lwt.catch
          (fun () ->
            Lwt_unix.with_timeout 5. (fun () ->
                let* response, resp_body = Cohttp_lwt_unix.Client.get ~headers uri in
                let+ raw = Limits.response resp_body in
                let status = Cohttp.Code.code_of_status (Cohttp.Response.status response) in
                Ok (status, raw)))
          (function
            | Lwt_unix.Timeout -> Lwt.return (invalid "request timed out")
            | Limits.Oversize -> Lwt.return (invalid "response exceeded size limit")
            | _ -> Lwt.return (invalid "connection failed"))

  let decode_entry t json =
    let field name = Yojson.Safe.Util.member name json in
    let opt_int64 name =
      match field name with
      | `Null -> Ok None
      | v -> ( match int64 v with Some n -> Ok (Some n) | None -> invalid ("invalid " ^ name))
    in
    match
      ( field "key",
        int64 (field "rev"),
        int64 (field "lsn"),
        int64 (field "commit_ts_ms"),
        int64 (field "valid_from_ms"),
        field "author",
        field "payload" )
    with
    | ( `String key,
        Some rev,
        Some lsn,
        Some commit_ts_ms,
        Some valid_from_ms,
        `String author,
        `String payload_raw )
      when rev > 0L && lsn > 0L -> (
        let*? valid_to_ms = opt_int64 "valid_to_ms" in
        match
          try Ok (Limits.parse payload_raw)
          with Limits.Invalid_json | Yojson.Json_error _ -> invalid "malformed entry payload JSON"
        with
        | Error _ as err -> err
        | Ok payload_json -> (
            match t.decode payload_json with
            | Error msg -> invalid ("entry decode failed: " ^ msg)
            | Ok value ->
                Ok
                  {
                    key;
                    position = Int64.to_int rev;
                    rev;
                    lsn;
                    commit_ts_ms;
                    valid_from_ms;
                    valid_to_ms;
                    author;
                    value;
                  }))
    | _ -> invalid "malformed entry frame"

  let latest t ~key =
    if not (text key) then Lwt.return (invalid "key must be nonempty text")
    else
      let+ res = get_json ~path:"/v1/entity" ~query:[ ("type", t.name); ("key", key) ] in
      match res with
      | Error _ as err -> err
      | Ok (404, _) -> Ok None
      | Ok (200, raw) -> (
          try
            let doc = Limits.parse raw in
            match Yojson.Safe.Util.member "found" doc with
            | `Bool false -> Ok None
            | `Bool true -> Result.map Option.some (decode_entry t doc)
            | _ -> invalid "malformed entity response"
          with Limits.Invalid_json | Yojson.Json_error _ | Yojson.Safe.Util.Type_error _ ->
            invalid "malformed entity response")
      | Ok (status, _) -> invalid (Printf.sprintf "entity lookup failed (HTTP %d)" status)

  let rec take n acc = function
    | _ when n <= 0 -> List.rev acc
    | [] -> List.rev acc
    | x :: xs -> take (n - 1) (x :: acc) xs

  let history_query t ~key ~select =
    if not (text key) then Lwt.return (invalid "key must be nonempty text")
    else
      let+ res =
        get_json ~path:"/v1/history"
          ~query:[ ("type", t.name); ("key", key); ("limit", "100000") ]
      in
      match res with
      | Error _ as err -> err
      | Ok (404, _) -> Ok []
      | Ok (200, raw) -> (
          try
            let doc = Limits.parse raw in
            match Yojson.Safe.Util.member "revisions" doc with
            | `List frames ->
                let live_with_pos =
                  List.filter_map
                    (fun frame ->
                      let is_live =
                        match Yojson.Safe.Util.member "kind" frame with
                        | `String "live" | `Null -> true
                        | _ -> false
                      in
                      if not is_live then None
                      else
                        match int64 (Yojson.Safe.Util.member "rev" frame) with
                        | Some rev when rev > 0L -> Some (Int64.to_int rev, frame)
                        | _ -> None)
                    frames
                in
                let chosen = select live_with_pos in
                let rec decode_all acc = function
                  | [] -> Ok (List.rev acc)
                  | (_, frame) :: rest -> (
                      match decode_entry t frame with
                      | Error _ as err -> err
                      | Ok entry -> decode_all (entry :: acc) rest)
                in
                decode_all [] chosen
            | _ -> invalid "malformed history response"
          with Limits.Invalid_json | Yojson.Json_error _ | Yojson.Safe.Util.Type_error _ ->
            invalid "malformed history response")
      | Ok (status, _) -> invalid (Printf.sprintf "history lookup failed (HTTP %d)" status)

  let after t ~key ~position ~limit =
    if not (text key) then Lwt.return (invalid "key must be nonempty text")
    else if limit <= 0 then Lwt.return (Ok [])
    else
      history_query t ~key ~select:(fun items ->
          items
          |> List.filter (fun (pos, _) -> pos > position)
          |> List.sort (fun (a, _) (b, _) -> Int.compare a b)
          |> take limit [])

  let before t ~key ~position ~limit =
    if not (text key) then Lwt.return (invalid "key must be nonempty text")
    else if limit <= 0 then Lwt.return (Ok [])
    else
      history_query t ~key ~select:(fun items ->
          items
          |> List.filter (fun (pos, _) -> pos < position)
          |> List.sort (fun (a, _) (b, _) -> Int.compare b a)
          |> take limit []
          |> List.rev)

  let keys ?prefix ?limit t =
    match limit with
    | Some n when n <= 0 -> Lwt.return (Ok [])
    | _ ->
        let query =
          ("type", t.name)
          :: (match prefix with Some p when p <> "" -> [ ("prefix", p) ] | _ -> [])
          @ match limit with Some n -> [ ("limit", string_of_int n) ] | None -> []
        in
        let+ res = get_json ~path:"/v1/keys" ~query in
        match res with
        | Error _ as err -> err
        | Ok (200, raw) -> (
            try
              let doc = Limits.parse raw in
              match Yojson.Safe.Util.member "keys" doc with
              | `List items ->
                  let rec extract acc = function
                    | [] -> Ok (List.rev acc)
                    | item :: rest -> (
                        match Yojson.Safe.Util.member "key" item with
                        | `String k -> extract (k :: acc) rest
                        | _ -> invalid "malformed keys entry")
                  in
                  extract [] items
              | _ -> invalid "malformed keys response"
            with Limits.Invalid_json | Yojson.Json_error _ | Yojson.Safe.Util.Type_error _ ->
              invalid "malformed keys response")
        | Ok (status, _) -> invalid (Printf.sprintf "keys lookup failed (HTTP %d)" status)

  let build_event_json (it : item) =
    let*? () = if not (text it.key) then invalid "key must be nonempty text" else Ok () in
    let*? req_id =
      match it.request_id with
      | None -> Ok (fresh_request_id ())
      | Some s when text s -> Ok s
      | Some _ -> invalid "request_id must be nonempty text"
    in
    let first = Option.value it.valid_from_ms ~default:(now_ms ()) in
    let*? () =
      if Option.fold ~none:false ~some:(fun last -> last <= first) it.valid_to_ms then
        invalid "valid_to_ms must be greater than valid_from_ms"
      else Ok ()
    in
    let*? encoded_refs = encode_refs it.refs in
    let*? payload = encoded it.payload_json in
    let integer n = `Intlit (Int64.to_string n) in
    let schema = Printf.sprintf "uf.log:%s@%d" it.schema_name it.schema_version in
    let author = default_author () in
    let fields =
      [
        ("request_id", `String req_id);
        ("schema", `String schema);
        ("author", `String author);
        ("entity_type", `String it.schema_name);
        ("key", `String it.key);
        ("valid_from_ms", integer first);
        ("valid_to_ms", Option.fold ~none:`Null ~some:integer it.valid_to_ms);
        ("payload", `String payload);
      ]
      @ (match it.expected_rev with None -> [] | Some r -> [ ("expected_rev", integer r) ])
      @ (match it.expected_lsn with None -> [] | Some l -> [ ("expected_lsn", integer l) ])
      @ if encoded_refs = [] then [] else [ ("refs", `List encoded_refs) ]
    in
    Ok (`Assoc fields)

  let append_batch ?(atomic = true) items =
    let prepared =
      try
        let*? uri = endpoint_uri ~path:"/v1/append-batch" () in
        let*? headers = make_headers ~content_type:true () in
        let rec build acc = function
          | [] -> Ok (List.rev acc)
          | it :: rest ->
              let*? ev = build_event_json it in
              build (ev :: acc) rest
        in
        let*? events = build [] items in
        let*? body = encoded (`Assoc [ ("atomic", `Bool atomic); ("events", `List events) ]) in
        Ok (uri, headers, body)
      with
      | Invalid_argument _ | Failure _ | Yojson.Json_error _ | Limits.Invalid_json
      | Yojson.Safe.Util.Type_error _ ->
          invalid "invalid batch configuration or encoded payload"
    in
    match failed_str prepared with
    | Error _ as err -> Lwt.return err
    | Ok (uri, headers, body) ->
        Lwt.catch
          (fun () ->
            Lwt_unix.with_timeout 5. (fun () ->
                let* response, resp_body =
                  Cohttp_lwt_unix.Client.post ~headers
                    ~body:(Cohttp_lwt.Body.of_string body) uri
                in
                let+ raw = Limits.response resp_body in
                let status = Cohttp.Code.code_of_status (Cohttp.Response.status response) in
                if status = 200 then Ok (Limits.parse raw)
                else if status = 409 then Error (Conflict (parse_conflict_message raw))
                else fail_err (Printf.sprintf "Recollect: append-batch failed (HTTP %d)" status)))
          (function
            | Lwt_unix.Timeout -> Lwt.return (fail_err "Recollect: request timed out")
            | Limits.Oversize -> Lwt.return (fail_err "Recollect: response exceeded size limit")
            | Limits.Invalid_json | Yojson.Json_error _ | Yojson.Safe.Util.Type_error _ ->
                Lwt.return (fail_err "Recollect: malformed response")
            | _ -> Lwt.return (fail_err "Recollect: connection failed"))

  let get_parsed ~path ~query ~label =
    let+ res = get_json ~path ~query in
    match res with
    | Error _ as err -> err
    | Ok (200, raw) -> (
        try Ok (Limits.parse raw)
        with Limits.Invalid_json | Yojson.Json_error _ -> invalid ("malformed " ^ label ^ " response"))
    | Ok (status, _) -> invalid (Printf.sprintf "%s failed (HTTP %d)" label status)

  let graph ?(direction = "out") ?(depth = 3) ?known_at ?valid_at ?(edge_kinds = [])
      ?(include_payload = true) ~entity_type ~key () =
    if not (text entity_type && text key) then
      Lwt.return (invalid "entity_type and key must be nonempty text")
    else
      let query =
        [
          ("type", entity_type);
          ("key", key);
          ("direction", direction);
          ("depth", string_of_int depth);
          ("include_payload", if include_payload then "true" else "false");
        ]
        @ (match known_at with None -> [] | Some n -> [ ("known_at", Int64.to_string n) ])
        @ (match valid_at with None -> [] | Some n -> [ ("valid_at", Int64.to_string n) ])
        @ List.map (fun k -> ("edge_kind", k)) edge_kinds
      in
      get_parsed ~path:"/v1/graph" ~query ~label:"graph"

  let reconstruct ?known_at ?valid_at ?policy () =
    let query =
      (match known_at with None -> [] | Some n -> [ ("known_at", Int64.to_string n) ])
      @ (match valid_at with None -> [] | Some n -> [ ("valid_at", Int64.to_string n) ])
      @ match policy with None -> [] | Some p -> [ ("policy", p) ]
    in
    get_parsed ~path:"/v1/reconstruct" ~query ~label:"reconstruct"

  let replay ?(after_lsn = 0L) ?(limit = 1000) () =
    let query = [ ("after_lsn", Int64.to_string after_lsn); ("limit", string_of_int limit) ] in
    get_parsed ~path:"/v1/replay" ~query ~label:"replay"
end
