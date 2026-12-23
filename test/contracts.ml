open Support
open Yojson.Safe.Util

let consumer () =
  Unix.mkdir "consumer" 0o700;
  write "consumer/client.ml" (read ".uf/client.ml");
  write "consumer/dune-project" "(lang dune 3.11)";
  write "consumer/dune"
    "(executable (name demo) (libraries lwt yojson ppx_deriving_yojson.runtime) (preprocess (pps \
     ppx_deriving_yojson)))";
  write "consumer/demo.ml" (fixture "client");
  ignore (cmd [ "dune"; "exec"; "--root"; "consumer"; "./demo.exe" ])

let smoke () =
  with_project "" (fun () ->
      save "uf.json" (json {|{"anonymous_discovery":["http","mcp","grpc"]}|});
      build ();
      login ();
      let body = json {|{"total":100,"people":3}|}
      and expected = json {|{"each":33,"remainder":1}|} in
      eq (local ~body "split" []) expected;
      with_server (fun base _ _ ->
          eq (result (post base "split" body)) expected;
          eq (field (field (tool base "split" body) "result") "structuredContent") expected;
          assert (code (post base "split" (json {|{"total":1,"people":0}|})) = 422));
      has (cli ~deny:true [ "preview"; "split"; "{} " ]) "--input JSON";
      save "requests.json" (json {|{"split":{"obsolete":true}}|});
      let diagnostic = cli ~deny:true [ "build" ] in
      has diagnostic "uf: Invalid input example in requests.json";
      assert (
        (not (contains diagnostic "Fatal error")) && not (contains diagnostic "unexpected exit"));
      Sys.remove "requests.json";
      let original = read "functions.ml" in
      List.iter
        (fun name ->
          write "functions.ml"
            (original
            ^ Printf.sprintf
                "\n\
                 let%%universal %s : request -> (receipt,string) result = split\n\
                 [@@description \"Alias\"] [@@scope \"quote:read\"]\n"
                name);
          build ();
          eq (json (cli [ "run"; name; "--total"; "100"; "--people"; "3" ])) expected)
        [ "serve"; "run"; "build" ];
      write "functions.ml" (replace original "[@@scope" "[@@missing");
      has (cli ~deny:true [ "build" ]) "Expected one nonempty")

let development () =
  with_project "" (fun () ->
      build ();
      login ();
      let original = read "functions.ml" in
      let n = port () in
      let server = spawn [ uf; "dev"; "--port"; string_of_int n ] in
      Fun.protect
        ~finally:(fun () -> stop server)
        (fun () ->
          let loaded phrase =
            assert (alive server);
            try contains (text (result (get (url n) "/openapi.json"))) phrase
            with Unix.Unix_error _ -> false
          in
          wait (fun () -> loaded "Split whole credits");
          write "functions.ml" (replace original "Split whole credits" "Share named credits");
          wait (fun () -> loaded "Share named credits"));
      write "functions.ml"
        (original
       ^ {|
let%universal breakdown : request -> (receipt,string) result = split
[@@description "Estimate shares."] [@@group "Estimates"]
[@@operation_id "estimate"] [@@scope "audit:read"]
|}
        );
      build ();
      let entry =
        load ".uf/functions.json" |> to_list |> List.find (fun j -> string j "name" = "estimate")
      in
      assert (string entry "group" = "Estimates" && string entry "scope" = "audit:read");
      edit "functions.ml" "[@@operation_id \"estimate\"]" "[@@operation_id \"split\"]";
      has (cli ~deny:true [ "build" ]) "duplicate operation_id")

let orders () =
  with_project "orders" (fun () ->
      build ();
      login ();
      has (cli [ "check" ]) "passed";
      Sys.remove "requests.json";
      let original = read "functions.ml" and lock = read "uf-proto.lock" in
      let input =
        {|submit { input { customer:"Sam" delivery {city:"Bath" postcode:"BA1"} priority:URGENT notes:"Keep upright" } }|}
      in
      let old = Wire.protobuf "encode" "uf.v1.PreviewRequest" input in
      let reordered =
        original |> fun s ->
        replace s "Normal | Urgent" "Urgent | Normal" |> fun s ->
        replace s "  customer : string;\n  delivery : address;"
          "  delivery : address;\n  customer : string;"
        |> fun s ->
        replace s "  | Empty_order\n  | Invalid_quantity of string"
          "  | Invalid_quantity of string\n  | Empty_order"
      in
      write "functions.ml" reordered;
      build ();
      assert (read "uf-proto.lock" = lock);
      let decoded = Wire.protobuf "decode" "uf.v1.PreviewRequest" old in
      List.iter (has decoded) [ "Sam"; "URGENT"; "Bath"; "Keep upright" ];
      let removed =
        replace
          (replace reordered "  notes : string option;" "  gift : bool option;")
          "note = q.notes" "note = None"
      in
      write "functions.ml" removed;
      build ();
      let stable = read "uf-proto.lock" in
      let fields = list (field (load "uf-proto.lock") "scopes") "PreviewInput" in
      let find name = List.find (fun j -> string j "name" = name) fields in
      assert (field (find "notes") "active" = `Bool false);
      assert (to_int (field (find "gift") "number") > to_int (field (find "notes") "number"));
      List.iter
        (fun (s, error) ->
          write "functions.ml" s;
          has (cli ~deny:true [ "build" ]) error;
          assert (read "uf-proto.lock" = stable))
        [
          (reordered, "was removed");
          (replace removed "gift : bool option" "gift : int option", "changed protobuf type");
          (replace removed "Urgent | Normal" "Urgent", "zero enum value");
        ];
      write "functions.ml" removed;
      write "policies.ml" "let http = Policy.protocols [Http]\n";
      write "functions.ml" ("[@@@policy Policies.http]\n" ^ removed);
      build ();
      assert (read "uf-proto.lock" = stable);
      write "functions.ml" removed;
      build ();
      assert (read "uf-proto.lock" = stable))

let diagnostics () =
  with_project "platform" (fun () ->
      Unix.mkdir "existing" 0o700;
      write "existing/.gitignore" "keep-me";
      write "existing/board" "existing project";
      ignore (cli [ "init"; "existing" ]);
      assert (read "existing/.gitignore" = "keep-me\n.uf/\n.ufs/\n.env\n");
      assert (read "existing/board" = "existing project");
      let source = read "existing/functions.ml" in
      has (cli ~deny:true [ "init"; "existing" ]) "Refusing to overwrite";
      assert (read "existing/functions.ml" = source);
      let socket = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
      Fun.protect
        ~finally:(fun () -> Unix.close socket)
        (fun () ->
          Unix.bind socket (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
          let n =
            match Unix.getsockname socket with Unix.ADDR_INET (_, n) -> n | _ -> assert false
          in
          has (cli ~deny:true [ "doctor"; "--port"; string_of_int n ]) "unavailable");
      Array.iter
        (fun p ->
          if Filename.check_suffix p ".sql" then assert ((Unix.stat p).Unix.st_perm = 0o644))
        (Sys.readdir ".");
      assert ((Unix.stat ".").Unix.st_perm = 0o700);
      ignore (cli [ "key" ]);
      assert ((Unix.stat ".env").Unix.st_perm = 0o600);
      let unused = port () in
      let postgrest_url = url unused in
      edit "uf.json" "http://127.0.0.1:3392" postgrest_url;
      build ();
      login ();
      let unreachable = cli ~deny:true [ "run"; "quote"; "--units"; "3"; "--price"; "4" ] in
      has unreachable postgrest_url;
      has unreachable "docker compose up -d --wait";
      let valid_to_snippet =
        read (root ^ "/examples/recollect/functions.ml") |> fun s ->
        replace s "valid_from_ms : int }" "valid_from_ms : int; end_ms : int }" |> fun s ->
        replace s "~valid_from:(fun reading -> Int64.of_int reading.valid_from_ms)"
          "~valid_from:(fun reading -> Int64.of_int reading.valid_from_ms)\n\
          \       ~valid_to:(fun reading -> Some (Int64.of_int reading.end_ms))"
      in
      write "functions.ml" valid_to_snippet;
      build ());
  with_project "" (fun () ->
      let original = read "functions.ml" in
      build ();
      let check_collision ~occupy ~serve_port ~role =
        let sock = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
        Fun.protect
          ~finally:(fun () -> Unix.close sock)
          (fun () ->
            Unix.setsockopt sock Unix.SO_REUSEADDR true;
            Unix.bind sock (Unix.ADDR_INET (Unix.inet_addr_loopback, occupy));
            Unix.listen sock 1;
            let err = cli ~deny:true [ "serve"; "--port"; string_of_int serve_port ] in
            has err (Printf.sprintf "port %d (%s) is already in use" occupy role);
            has err (string_of_int serve_port);
            has err (string_of_int (serve_port + 1));
            assert ((not (contains err "Fatal error")) && not (contains err "Unix_error")))
      in
      let p = port () in
      check_collision ~occupy:p ~serve_port:p ~role:"HTTP/MCP";
      let p2 = port () in
      check_collision ~occupy:(p2 + 1) ~serve_port:p2 ~role:"gRPC";
      write "functions.ml" (original ^ "\nlet broken : int = \"not_an_int\"\n");
      let compile_err = cli ~deny:true [ "build" ] in
      has compile_err "uf: build failed";
      assert (not (contains compile_err "opam failed"));
      write "functions.ml" original;
      let saved_switch = Option.value (Sys.getenv_opt "OPAMSWITCH") ~default:"" in
      Fun.protect
        ~finally:(fun () -> env "OPAMSWITCH" saved_switch)
        (fun () ->
          env "OPAMSWITCH" "uf-missing-switch-for-test";
          has (cli ~deny:true [ "build" ]) "uf: opam failed"));
  with_project "bank" (fun () ->
      let unused = port () in
      let postgrest_url = url unused in
      edit "uf.json" "http://127.0.0.1:3391" postgrest_url;
      ignore (cli [ "key" ]);
      let err = cli ~deny:true [ "build" ] in
      has err postgrest_url;
      has err "docker compose up -d --wait")

let main () =
  smoke ();
  development ();
  orders ();
  diagnostics ()
