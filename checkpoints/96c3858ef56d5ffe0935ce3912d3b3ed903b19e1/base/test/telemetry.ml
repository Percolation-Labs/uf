open Support
open Yojson.Safe.Util

let attrs span =
  list span "attributes"
  |> List.map (fun a -> (string a "key", field (field a "value") "stringValue"))

let attr span key = Option.value (List.assoc_opt key (attrs span)) ~default:`Null

let main () =
  with_project ~db:true "workflows" (fun () ->
      write "functions.ml" (read "functions.ml" ^ fixture "telemetry");
      build ();
      let manifest = load ".uf/events.json" in
      List.iter
        (fun j -> grant (string j "name") (string j "scope"))
        (load ".uf/functions.json" |> to_list);
      grant "flaky" "reports:run";
      List.iter
        (fun j ->
          List.iter
            (fun (name, scope) -> grant name (to_string scope))
            (field j "required" |> to_assoc))
        (list manifest "subscriptions");
      login ();
      ignore (cli [ "subscriptions"; "activate"; "--subject"; "sam" ]);
      let spans = ref [] and metrics = ref [] in
      mock
        (fun req raw ->
          let path = Uri.path (Cohttp.Request.uri req) in
          let doc = json raw in
          assert (Cohttp.Header.get (Cohttp.Request.headers req) "authorization" = None);
          if path = "/v1/traces" then
            List.iter
              (fun r -> List.iter (fun s -> spans := list s "spans" @ !spans) (list r "scopeSpans"))
              (list doc "resourceSpans");
          if path = "/v1/metrics" then
            List.iter
              (fun r ->
                List.iter (fun s -> metrics := list s "metrics" @ !metrics) (list r "scopeMetrics"))
              (list doc "resourceMetrics");
          reply (`Assoc []))
        (fun endpoint ->
          env "OTEL_EXPORTER_OTLP_ENDPOINT" endpoint;
          env "OTEL_SERVICE_NAME" "uf-telemetry-test";
          with_server (fun base port _ ->
              let trace = "1234567890abcdef1234567890abcdef" and parent = "0123456789abcdef" in
              let headers = ("traceparent", "00-" ^ trace ^ "-" ^ parent ^ "-01") :: bearer () in
              let echo () = List.filter (fun s -> string s "name" = "uf.echo") !spans in
              assert (code (http ~headers ~body:(json {|{"value":918273}|}) (base ^ "/echo")) = 200);
              wait (fun () -> echo () <> []);
              let s = List.hd (echo ()) in
              assert (string s "traceId" = trace && string s "parentSpanId" = parent);
              let c, h, _ =
                http
                  ~headers:(("Idempotency-Key", "dag") :: headers)
                  ~body:(json {|{"amounts":[3,1,2],"strict":true}|})
                  (base ^ "/report")
              in
              assert (c = 202);
              let location = Uri.of_string (Option.get (Cohttp.Header.get h "location")) in
              let ref = Option.get (Uri.get_query_param location "run_id") in
              assert (field (field (drain ref) "result") "total" = `Int 6);
              let attempts =
                List.filter
                  (fun s ->
                    attr s "uf.run_id" = `String ref && attr s "uf.execution" = `String "attempt")
                  !spans
              in
              assert (attempts <> [] && List.for_all (fun s -> string s "traceId" = trace) attempts);
              let leaves =
                List.filter (fun s -> attr s "uf.node" <> `Null) attempts
                |> List.map (fun s -> string s "spanId")
              in
              assert (List.length leaves = 5);
              assert (
                List.exists
                  (fun s ->
                    List.length
                      (List.filter
                         (fun l -> List.mem (string l "spanId") leaves)
                         (match field s "links" with `List xs -> xs | _ -> []))
                    >= 4)
                  attempts);
              assert (List.exists (fun s -> attr s "uf.task" = `String "summarise") attempts);
              let event =
                result
                  (http
                     ~headers:(("Idempotency-Key", "event") :: headers)
                     ~body:(json {|{"value":8}|}) (base ^ "/publish_signal"))
              in
              ignore (work ());
              ignore (work ());
              let receiving =
                List.find
                  (fun s ->
                    attr s "uf.operation" = `String "receive"
                    && attr s "uf.execution" = `String "attempt")
                  !spans
              in
              let ack =
                List.find
                  (fun s ->
                    attr s "uf.operation" = `String "ack"
                    && attr s "uf.execution" = `String "attempt")
                  !spans
              in
              assert (string receiving "traceId" = trace && string ack "traceId" = trace);
              assert (string ack "parentSpanId" = string receiving "spanId");
              assert (attr receiving "uf.event_id" = field event "event_id");
              let ref =
                local ~body:(json {|{"value":7}|}) "retrying" [ "--key"; "retry" ] |> Execution.id
              in
              let rec retry n =
                assert (n > 0);
                let s = status ref in
                if string s "state" = "succeeded" then s
                else (
                  ignore (work ());
                  ignore
                    (sql
                       ("update uf.tasks set due=now() where run_id=" ^ q ref
                      ^ " and state='queued'"));
                  retry (n - 1))
              in
              eq (field (retry 25) "result") (json {|{"value":7}|});
              let attempts =
                List.filter
                  (fun s -> attr s "uf.run_id" = `String ref && attr s "uf.node" <> `Null)
                  !spans
              in
              assert (List.length attempts = 2);
              assert (
                List.sort_uniq compare (List.map (fun s -> attr s "uf.attempt") attempts)
                = [ `String "1"; `String "2" ]);
              assert (
                List.sort_uniq compare
                  (List.map (fun s -> field (field s "status") "code") attempts)
                = [ `Int 1; `Int 2 ]);
              ignore (Wire.call ~headers (port + 1) "Echo" "submit {input {value:2}}");
              ignore
                (mcp ~headers base "tools/call" (json {|{"name":"echo","arguments":{"value":3}}|}));
              wait (fun () -> List.length (echo ()) = 3);
              assert (List.for_all (fun s -> string s "traceId" = trace) (echo ()));
              let unsampled = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" in
              List.iter
                (fun parent ->
                  assert (
                    code
                      (http
                         ~headers:(("traceparent", parent) :: bearer ())
                         ~body:(json {|{"value":1}|}) (base ^ "/echo"))
                    = 200))
                [ "00-" ^ unsampled ^ "-0123456789abcdef-00"; "invalid" ];
              wait (fun () -> List.length (echo ()) = 4);
              assert (not (List.exists (fun s -> string s "traceId" = unsampled) !spans));
              ignore (cli [ "observe"; "--once" ]);
              assert (
                List.sort_uniq String.compare (List.map (fun m -> string m "name") !metrics)
                = [
                    "uf.queue.cleanup";
                    "uf.queue.oldest_wait_seconds";
                    "uf.queue.runnable";
                    "uf.queue.running";
                  ]);
              let serial = text (`List !spans) in
              List.iter
                (fun secret -> assert (not (contains serial secret)))
                [ "private-failure"; "918273"; "eyJ"; "amounts" ]);
          env "OTEL_EXPORTER_OTLP_ENDPOINT" "http://127.0.0.1:1";
          eq (local ~body:(json {|{"value":5}|}) "echo" []) (json {|{"value":5}|})))
