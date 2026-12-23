open Support
open Yojson.Safe.Util

let resolve_ufs_bin () =
  match Sys.getenv_opt "UF_RECOLLECT_BIN" with
  | Some s when String.trim s <> "" -> s
  | _ ->
      let candidate = Filename.concat (Filename.dirname root) "ufs/_build/default/bin/recollectd.exe" in
      if Sys.file_exists candidate then candidate else "recollectd"

let raw_req ?(headers = []) ?(body = "") ~meth url =
  run (Lwt_unix.with_timeout 20. (fun () -> request ~headers ~body ~meth url))

let main () =
  let prev_bin = Sys.getenv_opt "UF_RECOLLECT_BIN" in
  let prev_wh = Sys.getenv_opt "WEBHOOK_SECRET" in
  let prev_out = Sys.getenv_opt "OUTBOUND_WEBHOOK_SECRET" in
  let prev_cors = Sys.getenv_opt "UF_CORS_ORIGINS" in
  env "UF_RECOLLECT_BIN" (resolve_ufs_bin ());
  env "WEBHOOK_SECRET" "test-webhook-secret";
  env "OUTBOUND_WEBHOOK_SECRET" "test-webhook-secret";
  env "UF_CORS_ORIGINS" "https://app.example.com";
  Fun.protect
    ~finally:(fun () ->
      let restore k = function Some v -> env k v | None -> env k "" in
      restore "UF_RECOLLECT_BIN" prev_bin;
      restore "WEBHOOK_SECRET" prev_wh;
      restore "OUTBOUND_WEBHOOK_SECRET" prev_out;
      restore "UF_CORS_ORIGINS" prev_cors)
    (fun () ->
      let dir = Filename.temp_file "uf-webhooks-" "" in
      Unix.unlink dir;
      Unix.mkdir dir 0o700;
      let cwd = Sys.getcwd () in
      Fun.protect
        ~finally:(fun () -> Sys.chdir cwd)
        (fun () ->
          Sys.chdir dir;
          write "uf.json" (read (Filename.concat root "examples/webhooks/uf.json"));
          write "functions.ml" (read (Filename.concat root "examples/webhooks/functions.ml"));
          ignore (cli [ "build" ]);
          let tok = token ~subject:"ops" ~scopes:"webhooks:receive webhooks:send webhooks:read" () in
          with_server (fun base _port _proc ->
              (* 1. Unauthenticated GET /health *)
              let hc, _, hb = raw_req ~meth:`GET (base ^ "/health") in
              assert (hc = 200);
              assert (field (json hb) "status" = `String "ok");
              (* 2. CORS preflight & origin rejection *)
              let oc, oh, _ =
                raw_req ~meth:`OPTIONS
                  ~headers:[ ("Origin", "https://app.example.com") ]
                  (base ^ "/receive_webhook")
              in
              assert (oc = 204);
              assert (Cohttp.Header.get oh "access-control-allow-origin" = Some "https://app.example.com");
              let bc, _, _ =
                raw_req ~meth:`POST ~body:"{}"
                  ~headers:[ ("Origin", "https://evil.example") ]
                  (base ^ "/receive_webhook")
              in
              assert (bc = 403);
              (* 3. Inbound HMAC webhook: reject missing/bad sig, accept valid, dedup replay *)
              let body1 =
                {|{"event_id":"evt-1","event_type":"push","source":"github","summary":"commit 1"}|}
              in
              let c_missing, _, _ =
                raw_req ~meth:`POST ~body:body1
                  ~headers:[ ("Content-Type", "application/json") ]
                  (base ^ "/receive_webhook")
              in
              assert (c_missing = 401);
              let c_bad, _, _ =
                raw_req ~meth:`POST ~body:body1
                  ~headers:[ ("Content-Type", "application/json"); ("X-Hub-Signature-256", "sha256=deadbeef") ]
                  (base ^ "/receive_webhook")
              in
              assert (c_bad = 401);
              let sig1 =
                "sha256=" ^ Digestif.SHA256.(hmac_string ~key:"test-webhook-secret" body1 |> to_hex)
              in
              let c_ok, _, r_ok =
                raw_req ~meth:`POST ~body:body1
                  ~headers:
                    [
                      ("Content-Type", "application/json");
                      ("X-Hub-Signature-256", sig1);
                      ("X-GitHub-Delivery", "evt-1");
                    ]
                  (base ^ "/receive_webhook")
              in
              assert (c_ok = 200);
              let j1 = json r_ok in
              assert (field j1 "status" = `String "accepted");
              assert (field j1 "received_by" = `String "webhook:receive_webhook");
              let c_dup, _, r_dup =
                raw_req ~meth:`POST ~body:body1
                  ~headers:
                    [
                      ("Content-Type", "application/json");
                      ("X-Hub-Signature-256", sig1);
                    ]
                  (base ^ "/receive_webhook")
              in
              assert (c_dup = 200);
              assert (field (json r_dup) "status" = `String "duplicate");
              (* 4. Outbound signed webhook -> loops back into receive_webhook *)
              let body2 =
                {|{"event_id":"evt-2","event_type":"deploy","source":"uf-outbound","summary":"shipped"}|}
              in
              let out_req =
                Yojson.Safe.to_string
                  (`Assoc
                     [
                       ("target_url", `String (base ^ "/receive_webhook"));
                       ("event_id", `String "evt-2");
                       ("payload", `String body2);
                     ])
              in
              let c_send, _, r_send =
                raw_req ~meth:`POST ~body:out_req
                  ~headers:
                    [
                      ("Authorization", "Bearer " ^ tok);
                      ("Content-Type", "application/json");
                    ]
                  (base ^ "/send_webhook")
              in
              assert (c_send = 200);
              assert (field (json r_send) "status_code" = `Int 200);
              (* 5. Verify both events stored in embedded Recollect *)
              let c_list, _, r_list =
                raw_req ~meth:`POST ~body:"{}"
                  ~headers:
                    [
                      ("Authorization", "Bearer " ^ tok);
                      ("Content-Type", "application/json");
                    ]
                  (base ^ "/list_webhook_events")
              in
              assert (c_list = 200);
              let ids = field (json r_list) "event_ids" |> to_list |> List.map to_string in
              assert (List.mem "evt-1" ids && List.mem "evt-2" ids))))
