open Support
open Lwt.Syntax
open Yojson.Safe.Util

type fault = Pass | Lose | Conflict | Unavailable | Malformed | Wrong_id

let fixture_source () =
  read (root ^ "/examples/recollect/functions.ml") |> fun s ->
  replace s "[@@retry 3]" "[@@retry 0]" |> fun s ->
  replace s "[@@exposure Internal]" "[@@exposure Public]"

let reading id =
  `Assoc [ ("sensor_id", `String id); ("temp_c", `Int 42); ("valid_from_ms", `Int 900) ]

let publish id =
  cli
    [
      "submit"; "--topic"; "sensors.readings"; "--idempotency-key"; id; "--input"; text (reading id);
    ]
  |> json

let lane () =
  cli [ "subscriptions" ] |> json |> to_list
  |> List.find (fun j -> string j "name" = "memory.readings")

let head () = field (lane ()) "head"
let retry () = ignore (cli [ "retry"; string (head ()) "run_id" ])
let skip () = ignore (cli [ "skip"; string (head ()) "run_id" ])

let expect_worker state =
  let result = work () in
  if string result "state" <> state then
    failwith ("Expected worker " ^ state ^ ", got " ^ text result);
  result

let count base = get base "/health" |> result |> fun j -> field j "record_count" |> to_int

let forward base req raw mode requests traceparents =
  assert (Cohttp.Request.meth req = `POST);
  assert (Uri.path (Cohttp.Request.uri req) = "/v1/append");
  assert (
    Cohttp.Header.get (Cohttp.Request.headers req) "authorization" = Some "Bearer sink-only-token");
  traceparents := Cohttp.Header.get (Cohttp.Request.headers req) "traceparent" :: !traceparents;
  let body = json raw in
  requests := body :: !requests;
  let body =
    match mode with
    | Conflict ->
        `Assoc
          (("payload", `String (string body "payload" ^ " "))
          :: List.remove_assoc "payload" (to_assoc body))
    | _ -> body
  in
  if mode = Unavailable then
    reply ~code:503 (`Assoc [ ("error", `String "temporarily unavailable") ])
  else
    let* code, _, raw = request ~body:(text body) (base ^ "/v1/append") in
    let receipt = json raw in
    match mode with
    | Lose ->
        assert (code = 200);
        reply ~code:503 (`Assoc [ ("error", `String "response lost after commit") ])
    | Malformed ->
        assert (code = 200);
        reply (`Assoc [])
    | Wrong_id ->
        assert (code = 200);
        reply
          (`Assoc
             (("request_id", `String "different-delivery")
             :: List.remove_assoc "request_id" (to_assoc receipt)))
    | _ -> reply ~code receipt

let recovery_case base mode fault id expected_count =
  mode := fault;
  ignore (publish id);
  let failed = expect_worker "failed" in
  assert (not (contains (text failed) "sink-only-token"));
  assert (count base = expected_count);
  mode := Pass;
  retry ();
  ignore (expect_worker "succeeded");
  assert (count base = expected_count)

let lost_response base mode requests =
  recovery_case base mode Lose "lost" 1;
  let last = List.hd !requests and first = List.nth !requests 1 in
  eq (field last "request_id") (field first "request_id");
  eq (field last "payload") (field first "payload");
  eq (field last "key") (`String "lost");
  eq (field last "entity_type") (`String "sensor.temp");
  eq (field last "valid_from_ms") (`Int 900);
  has (string last "request_id") "acceptance-sink";
  has (string last "request_id") "memory.readings";
  eq (field last "schema") (`String "uf.topic:sensors.readings@1");
  eq (field last "author") (field first "author");
  has (string last "author") "acceptance-sink";
  has (string last "author") "memory.readings";
  assert (field (json (string last "payload")) "request_id" = `Null);
  ignore (publish "lost");
  assert (work () = `Assoc []);
  assert (count base = 1)

let conflict_and_outage base mode =
  mode := Lose;
  ignore (publish "conflict");
  ignore (expect_worker "failed");
  mode := Conflict;
  retry ();
  ignore (expect_worker "rejected");
  assert (count base = 2);
  skip ();
  mode := Unavailable;
  ignore (publish "unavailable");
  ignore (expect_worker "failed");
  assert (count base = 2);
  mode := Pass;
  retry ();
  ignore (expect_worker "succeeded")

let delivery_cases base mode requests traceparents =
  lost_response base mode requests;
  conflict_and_outage base mode;
  recovery_case base mode Malformed "malformed" 4;
  recovery_case base mode Wrong_id "wrong-id" 5;
  assert (List.for_all Option.is_none !traceparents);
  let before = List.length !requests in
  ignore (local ~body:(reading "direct") "remember" [ "--key"; "direct" ]);
  ignore (expect_worker "rejected");
  assert (List.length !requests = before);
  assert (count base = 5);
  mode := Lose;
  ignore (publish "automatic");
  let id = string (head ()) "run_id" in
  ignore (sql ("update uf.runs set retries=1 where id=" ^ q id));
  ignore (expect_worker "queued");
  assert (count base = 6);
  mode := Pass;
  ignore (sql ("update uf.runs set due=now() where id=" ^ q id));
  ignore (expect_worker "succeeded");
  assert (count base = 6);
  assert (sql ("select attempts from uf.runs where id=" ^ q id) = "2");
  with_server (fun server_base _ _ ->
      let trace = "abcdef0123456789abcdef0123456789" and parent = "0123456789abcdef" in
      let headers =
        ("traceparent", "00-" ^ trace ^ "-" ^ parent ^ "-01")
        :: ("Idempotency-Key", "traced") :: bearer ()
      in
      assert (code (http ~headers ~body:(reading "traced") (server_base ^ "/publish_reading")) = 200);
      ignore (expect_worker "succeeded");
      assert (count base = 7);
      match List.hd !traceparents with
      | Some tp ->
          assert (String.length tp = 55);
          assert (String.starts_with ~prefix:("00-" ^ trace ^ "-") tp);
          assert (String.ends_with ~suffix:"-01" tp);
          assert (tp <> "00-" ^ trace ^ "-" ^ parent ^ "-01")
      | None -> failwith "expected traceparent header on /v1/append")

let with_destination f =
  let executable = Option.value (Sys.getenv_opt "UF_RECOLLECT_BIN") ~default:"recollectd" in
  let n = port () in
  let base = url n in
  let p =
    spawn
      [
        executable;
        "--dir";
        "recollect-data";
        "--port";
        string_of_int n;
        "--stream";
        "uf.acceptance";
      ]
  in
  Fun.protect
    ~finally:(fun () -> stop p)
    (fun () ->
      wait (fun () ->
          assert (alive p);
          try code (get base "/health") = 200 with Unix.Unix_error _ -> false);
      f base)

let main () =
  let keys = [ "UF_RECOLLECT_URL"; "UF_RECOLLECT_NAMESPACE"; "UF_RECOLLECT_TOKEN" ] in
  let saved = List.map (fun k -> (k, Option.value (Sys.getenv_opt k) ~default:"")) keys in
  Fun.protect
    ~finally:(fun () -> List.iter (fun (k, v) -> env k v) saved)
    (fun () ->
      with_project ~db:true "events" (fun () ->
          write "functions.ml" (read (root ^ "/examples/recollect/functions.ml"));
          build ();
          write "functions.ml" (fixture_source ());
          build ();
          login ();
          ignore (sql (read "platform.sql"));
          ignore (sql (read "topics.sql"));
          ignore (sql (read (root ^ "/examples/recollect/grants.sql")));
          grant "remember" "memory:write";
          ignore (cli [ "subscriptions"; "activate"; "--subject"; "consumer" ]);
          with_destination (fun base ->
              let mode = ref Pass and requests = ref [] and traceparents = ref [] in
              mock
                (fun req raw -> forward base req raw !mode requests traceparents)
                (fun proxy ->
                  env "UF_RECOLLECT_URL" proxy;
                  env "UF_RECOLLECT_NAMESPACE" "acceptance-sink";
                  env "UF_RECOLLECT_TOKEN" "sink-only-token";
                  delivery_cases base mode requests traceparents))))
