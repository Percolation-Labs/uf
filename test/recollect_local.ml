open Support
open Yojson.Safe.Util

let find_recollect_bin () =
  match Sys.getenv_opt "UF_RECOLLECT_BIN" with
  | Some p when String.trim p <> "" -> p
  | _ ->
      let built = "/Users/sirsh/code/ufs/_build/default/bin/recollectd.exe" in
      if Sys.file_exists built then built else "recollectd"

let mint_recollect_jwt ~secret ~subject =
  let jwk = Jose.Jwk.make_oct secret in
  let header = { (Jose.Header.make_header ~typ:"JWT" jwk) with kid = None } in
  let now = int_of_float (Unix.time ()) in
  let payload =
    `Assoc
      [
        ("iss", `String "uf-local");
        ("aud", `String "recollect");
        ("sub", `String subject);
        ("scope", `String "recollect:read recollect:write ufs:read ufs:write");
        ("iat", `Int now);
        ("nbf", `Int now);
        ("exp", `Int (now + 3600));
      ]
  in
  match Jose.Jwt.sign ~header ~payload jwk with
  | Ok jwt -> Jose.Jwt.to_string jwt
  | Error _ -> failwith "failed to sign test recollect JWT"

let parse_env_output raw =
  String.split_on_char '\n' raw
  |> List.filter_map (fun line ->
      match String.index_opt line '=' with
      | None -> None
      | Some i ->
          let k = String.sub line 0 i in
          let v = String.sub line (i + 1) (String.length line - i - 1) in
          Some (k, v))

let require_env pairs key =
  match List.assoc_opt key pairs with
  | Some v when String.trim v <> "" -> v
  | _ -> failwith ("expected non-empty env var " ^ key)

let config_validation () =
  with_project "conversations" (fun () ->
      save "uf.json"
        (json {|{"recollect":{"url":"https://recollect.example.com","namespace":"prod","token":"secret"}}|});
      has (cli ~deny:true [ "build" ]) "Do not store recollect tokens in uf.json";
      save "uf.json"
        (json {|{"recollect":{"url":"http://example.com:7420","namespace":"prod"}}|});
      has (cli ~deny:true [ "build" ]) "HTTPS or loopback HTTP";
      save "uf.json"
        (json {|{"recollect":{"url":"https://user:pass@example.com","namespace":"prod"}}|});
      has (cli ~deny:true [ "build" ]) "HTTPS or loopback HTTP";
      save "uf.json"
        (json {|{"recollect":{"url":"https://recollect.example.com?foo=bar","namespace":"prod"}}|});
      has (cli ~deny:true [ "build" ]) "HTTPS or loopback HTTP";
      save "uf.json" (json {|{"recollect":{"url":"http://127.0.0.1:7420","namespace":""}}|});
      has (cli ~deny:true [ "build" ]) "namespace")

let local_conversations () =
  with_project "conversations" (fun () ->
      (* Zero Postgres, zero Docker, zero SQL, .ufs/ gitignored *)
      assert (not (Sys.file_exists "compose.yaml"));
      Array.iter
        (fun f -> assert (not (Filename.check_suffix f ".sql")))
        (Sys.readdir ".");
      has (read ".gitignore") ".ufs/";
      has (read ".gitignore") ".uf/";
      has (read ".gitignore") ".env";

      build ();

      (* Post and read back as alice via uf run *)
      let alice_token = token ~subject:"alice" () in
      env "UF_TOKEN" alice_token;
      let posted =
        cli [ "run"; "post_message"; "--room"; "general"; "--body"; "hello from alice" ] |> json
      in
      eq (field posted "room") (`String "general");
      eq (field posted "position") (`Int 1);
      eq (field posted "rev") (`Int 1);
      eq (field posted "author") (`String "alice");
      eq (field posted "body") (`String "hello from alice");
      assert (Sys.file_exists ".ufs/endpoint.json");
      assert (read ".ufs/.gitignore" = "*\n");

      (* Post a second message as bob *)
      let bob_token = token ~subject:"bob" () in
      env "UF_TOKEN" bob_token;
      let posted2 =
        cli [ "run"; "post_message"; "--room"; "general"; "--body"; "hi alice" ] |> json
      in
      eq (field posted2 "position") (`Int 2);
      eq (field posted2 "author") (`String "bob");

      (* Verify list_messages returns both messages with verified caller authors *)
      let listed = cli [ "run"; "list_messages"; "--room"; "general" ] |> json in
      let msgs = list listed "messages" in
      assert (List.length msgs = 2);
      eq (field (List.nth msgs 0) "author") (`String "alice");
      eq (field (List.nth msgs 0) "body") (`String "hello from alice");
      eq (field (List.nth msgs 0) "position") (`Int 1);
      eq (field (List.nth msgs 1) "author") (`String "bob");
      eq (field (List.nth msgs 1) "body") (`String "hi alice");
      eq (field (List.nth msgs 1) "position") (`Int 2);

      (* Verify pagination (after / before) and keys *)
      let after1 =
        cli [ "run"; "list_messages"; "--room"; "general"; "--after"; "1" ] |> json |> fun j ->
        list j "messages"
      in
      assert (List.length after1 = 1);
      eq (field (List.hd after1) "position") (`Int 2);

      let before2 =
        cli [ "run"; "list_messages"; "--room"; "general"; "--before"; "2" ] |> json |> fun j ->
        list j "messages"
      in
      assert (List.length before2 = 1);
      eq (field (List.hd before2) "position") (`Int 1);

      let rooms = cli [ "run"; "list_rooms" ] |> json |> fun j -> list j "rooms" in
      assert (List.mem (`String "general") rooms);

      (* Serve via uf serve: verify .uf/endpoint.json, HTTP, MCP, CAS conflict, and uf exec *)
      env "UF_TOKEN" alice_token;
      with_server (fun base p _ ->
          assert (Sys.file_exists ".uf/endpoint.json");
          let ep = load ".uf/endpoint.json" in
          eq (field ep "url") (`String base);
          eq (field ep "port") (`Int p);
          assert (field ep "pid" |> to_int > 0);

          (* HTTP invoke *)
          let http_post =
            post base "post_message"
              (`Assoc [ ("room", `String "general"); ("body", `String "over http") ])
          in
          assert (code http_post = 200);
          eq (field (result http_post) "author") (`String "alice");
          eq (field (result http_post) "position") (`Int 3);

          (* MCP tools/list + tools/call *)
          let tools_resp = mcp base "tools/list" (`Assoc []) |> result in
          let tool_names =
            field (field tools_resp "result") "tools" |> to_list
            |> List.map (fun t -> string t "name")
          in
          List.iter
            (fun expected -> assert (List.mem expected tool_names))
            [ "post_message"; "list_messages"; "list_rooms"; "save_note"; "get_note" ];

          let mcp_call =
            tool base "post_message"
              (`Assoc [ ("room", `String "general"); ("body", `String "via mcp") ])
          in
          let sc = field (field mcp_call "result") "structuredContent" in
          eq (field sc "author") (`String "alice");
          eq (field sc "position") (`Int 4);

          (* CAS expected_rev: succeed on rev 0 -> 1 -> 2, conflict on stale rev 1 *)
          let n1 =
            post base "save_note"
              (`Assoc
                 [
                   ("room", `String "general");
                   ("content", `String "v1");
                   ("expected_rev", `Int 0);
                 ])
          in
          assert (code n1 = 200);
          eq (field (result n1) "rev") (`Int 1);

          let n2 =
            post base "save_note"
              (`Assoc
                 [
                   ("room", `String "general");
                   ("content", `String "v2");
                   ("expected_rev", `Int 1);
                 ])
          in
          assert (code n2 = 200);
          eq (field (result n2) "rev") (`Int 2);

          let stale =
            post base "save_note"
              (`Assoc
                 [
                   ("room", `String "general");
                   ("content", `String "stale");
                   ("expected_rev", `Int 1);
                 ])
          in
          assert (code stale = 422);
          has (text (result stale)) "Version_conflict";

          let latest_note = post base "get_note" (`Assoc [ ("room", `String "general") ]) in
          assert (code latest_note = 200);
          eq (field (result latest_note) "rev") (`Int 2);
          eq (field (result latest_note) "content") (`String "v2");
          eq (field (result latest_note) "author") (`String "alice");

          (* uf exec discovers running uf serve + local recollect *)
          env "UF_URL" "";
          env "UF_TOKEN" "";
          let env_out = cli [ "exec"; "--"; "sh"; "-c"; "env" ] in
          let pairs = parse_env_output env_out in
          let rec_url = require_env pairs "UF_RECOLLECT_URL" in
          has rec_url "http://127.0.0.1:";
          assert (require_env pairs "UF_RECOLLECT_NAMESPACE" = "local");
          ignore (require_env pairs "UF_RECOLLECT_TOKEN");
          assert (require_env pairs "UF_URL" = base);
          ignore (require_env pairs "UF_TOKEN"));

      (* Clean shutdown removed .uf/endpoint.json *)
      assert (not (Sys.file_exists ".uf/endpoint.json"));

      (* uf exec --serve starts a temporary server and injects UF_URL + UF_TOKEN + recollect vars *)
      env "UF_URL" "";
      env "UF_TOKEN" "";
      let serve_env_out = cli [ "exec"; "--serve"; "--"; "sh"; "-c"; "env" ] in
      let pairs = parse_env_output serve_env_out in
      has (require_env pairs "UF_RECOLLECT_URL") "http://127.0.0.1:";
      assert (require_env pairs "UF_RECOLLECT_NAMESPACE" = "local");
      ignore (require_env pairs "UF_RECOLLECT_TOKEN");
      has (require_env pairs "UF_URL") "http://127.0.0.1:";
      ignore (require_env pairs "UF_TOKEN");
      assert (not (Sys.file_exists ".uf/endpoint.json")))

let remote_recollect () =
  let executable = find_recollect_bin () in
  let remote_secret = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" in
  let remote_token = mint_recollect_jwt ~secret:remote_secret ~subject:"shared-client" in
  with_project "conversations" (fun () ->
      let n = port () in
      let remote_url = url n in
      let saved_secret = Option.value (Sys.getenv_opt "UF_SECRET") ~default:"" in
      env "UF_SECRET" remote_secret;
      let p =
        spawn
          [
            executable;
            "--dir";
            "remote-recollect-data";
            "--host";
            "127.0.0.1";
            "--port";
            string_of_int n;
            "--stream";
            "uf.shared";
            "--auth-mode";
            "dev-hs256";
            "--auth-issuer";
            "uf-local";
            "--auth-audience";
            "recollect";
          ]
      in
      env "UF_SECRET" saved_secret;
      Fun.protect
        ~finally:(fun () -> stop p)
        (fun () ->
          wait (fun () ->
              assert (alive p);
              try code (get remote_url "/health") = 200 with Unix.Unix_error _ -> false);
          save "uf.json"
            (`Assoc
               [
                 ( "recollect",
                   `Assoc [ ("url", `String remote_url); ("namespace", `String "shared") ] );
               ]);
          build ();
          env "UF_RECOLLECT_TOKEN" remote_token;
          env "UF_TOKEN" (token ~subject:"carol" ());
          let posted =
            cli [ "run"; "post_message"; "--room"; "shared-room"; "--body"; "remote hello" ]
            |> json
          in
          eq (field posted "author") (`String "carol");
          eq (field posted "position") (`Int 1);
          assert (not (Sys.file_exists ".ufs/endpoint.json"));

          let listed = cli [ "run"; "list_messages"; "--room"; "shared-room" ] |> json in
          let msgs = list listed "messages" in
          assert (List.length msgs = 1);
          eq (field (List.hd msgs) "body") (`String "remote hello");
          eq (field (List.hd msgs) "author") (`String "carol");

          let health = get remote_url "/health" |> result in
          assert (field health "record_count" |> to_int >= 1);

          let exec_env = cli [ "exec"; "--"; "sh"; "-c"; "env" ] |> parse_env_output in
          assert (require_env exec_env "UF_RECOLLECT_URL" = remote_url);
          assert (require_env exec_env "UF_RECOLLECT_NAMESPACE" = "shared");
          assert (require_env exec_env "UF_RECOLLECT_TOKEN" = remote_token)))

let main () =
  let keys =
    [
      "UF_RECOLLECT_BIN";
      "UF_RECOLLECT_URL";
      "UF_RECOLLECT_NAMESPACE";
      "UF_RECOLLECT_TOKEN";
      "UF_URL";
      "UF_TOKEN";
    ]
  in
  let saved = List.map (fun k -> (k, Option.value (Sys.getenv_opt k) ~default:"")) keys in
  Fun.protect
    ~finally:(fun () -> List.iter (fun (k, v) -> env k v) saved)
    (fun () ->
      env "UF_RECOLLECT_BIN" (find_recollect_bin ());
      config_validation ();
      local_conversations ();
      remote_recollect ())
