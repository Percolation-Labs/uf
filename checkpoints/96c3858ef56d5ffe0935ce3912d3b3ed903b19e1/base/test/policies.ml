open Support

let body = json {|{"amount":80,"paid":40}|}

let main () =
  with_project "" (fun () ->
      List.iter
        (fun p -> write p (read (root ^ "/examples/policies/" ^ p)))
        [ "functions.ml"; "policies.ml"; "checks.json" ];
      write "functions.ml" (read "functions.ml" ^ fixture "policies");
      build ();
      login ();
      ignore (cli [ "check" ]);
      with_server (fun base _ _ ->
          let paths = field (result (get base "/openapi.json")) "paths" in
          eq
            (field (field (field paths "/audit") "post") "x-scopes")
            (json {|["audit:read","finance:access","staff"]|});
          let resources = field (field (field paths "/audit") "post") "x-resources" in
          eq resources
            (json
               {|{"pools":[{"name":"compute","concurrency":1}],"timeout_seconds":2,"max_input_bytes":512}|});
          let pools = list (field (field (field paths "/hold") "post") "x-resources") "pools" in
          assert (List.map (fun p -> string p "name") pools = [ "compute"; "reports" ]);
          List.iter
            (fun scopes ->
              let jwt = token ~scopes () in
              assert (code (http ~headers:(auth jwt) ~body (base ^ "/audit")) = 403);
              let tools =
                list
                  (field (result (mcp ~headers:(auth jwt) base "tools/list" (`Assoc []))) "result")
                  "tools"
              in
              assert (not (List.exists (fun t -> string t "name" = "audit") tools)))
            [ "staff finance:access"; "staff audit:read"; "finance:access audit:read" ];
          assert (
            code (post base "audit" (`Assoc [ ("amount", `String (String.make 550 'x')) ])) = 413);
          assert (
            code (post base "balance" (`Assoc [ ("amount", `String (String.make 550 'x')) ])) = 422);
          List.iteri
            (fun i name ->
              let key = i + 1 in
              let job =
                request ~headers:(bearer ())
                  ~body:(text (`Assoc [ ("amount", `Int 80); ("paid", `Int key) ]))
                  (base ^ "/" ^ name)
              in
              Fun.protect
                ~finally:(fun () -> write ("done-" ^ string_of_int key) "")
                (fun () ->
                  wait (fun () -> Sys.file_exists (string_of_int key));
                  assert (code (post base "staff" body) = 200 && code (post base "audit" body) = 503);
                  assert (field (field (tool base "balance" body) "result") "isError" = `Bool true);
                  if name = "hold" then (
                    let c, _, _ = run job in
                    assert (c = 503);
                    assert (code (post base "balance" body) = 503)));
              let c, _, _ = run job in
              assert (c = if name = "hold" then 503 else 200);
              wait (fun () -> code (post base "balance" body) = 200))
            [ "hold"; "rows" ]);
      let original = read "functions.ml" in
      List.iter
        (fun (before, after, error) ->
          write "functions.ml" (replace original before after);
          has (cli ~deny:true [ "build" ]) error)
        [
          ("@@timeout 2", "@@timeout 6", "timeout must be");
          ("end\n", "end [@@policy reporting]\n", "inside the module");
          ("@@max_input_bytes 512", "@@max_input_bytes 5000", "max_input_bytes must be");
          ("@@@policy reporting", "@@@polciy reporting", "Unknown floating attribute");
          ("@@pool reports", "@@pool reports] [@@pool compute", "duplicate pool");
          ("@@@policy reporting", "@@@policy missing", "Unbound value");
          ( "@@timeout 2",
            "@@timeout 2] [@@exposure Public] [@@security Security.require ~exposure:Http \
             [\"extra\"]",
            "Cannot widen" );
        ];
      write "functions.ml" original;
      eq (local ~body "balance" []) (json {|{"due":40}|});
      edit "policies.ml" "\"staff\""
        "Option.value (Sys.getenv_opt \"TEST_STAFF\") ~default:\"staff\"";
      build ();
      env "TEST_STAFF" "other";
      has (cli ~deny:true ~body [ "call"; "balance" ]) "Resolved policies differ";
      env "TEST_STAFF" "staff";
      List.iter (fun p -> write p (read (root ^ "/examples/bank/" ^ p))) [ "uf.json"; "uf.lock" ];
      ignore (cli [ "build"; "--offline" ]);
      eq
        (field
           (field (field (field (load ".uf/openapi.json") "paths") "/get_account") "post")
           "x-scopes")
        (json {|["accounts:read","staff"]|}))
