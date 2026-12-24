open Support

let mktemp prefix =
  let dir = Filename.temp_file prefix "" in
  Unix.unlink dir;
  Unix.mkdir dir 0o700;
  dir

let with_dir dir f =
  let cwd = Sys.getcwd () in
  Fun.protect ~finally:(fun () -> Sys.chdir cwd) (fun () ->
      Sys.chdir dir;
      f ())

let test_multi_file () =
  let dir = mktemp "uf-multifile-" in
  with_dir dir (fun () ->
      write "uf.json" "{}\n";
      write "pricing.ml"
        {|let rate = 100
let calc seats = seats * rate
|};
      write "functions.ml"
        {|type req = { seats : int }
type resp = { cents : int }

let%universal quote : req -> (resp, string) result =
 fun r -> Ok { cents = Pricing.calc r.seats }
[@@description "Quote seats using sibling module."]
[@@scope "billing:quote"]
|};
      ignore (cli [ "key" ]);
      ignore (cli [ "build" ]);
      let tok = cli [ "token"; "sam" ] in
      env "UF_TOKEN" tok;
      let r1 = cli [ "run"; "quote"; "--seats"; "3" ] |> json in
      eq (field r1 "cents") (`Int 300);
      (* Edit sibling module and rebuild *)
      edit "pricing.ml" "let rate = 100" "let rate = 250";
      ignore (cli [ "build" ]);
      let r2 = cli [ "run"; "quote"; "--seats"; "3" ] |> json in
      eq (field r2 "cents") (`Int 750);
      (* Collision with reserved runtime module fails clearly *)
      write "main.ml" "let bad = 1\n";
      let err = cli ~deny:true [ "build" ] in
      has err "collides with a UF runtime module";
      Unix.unlink "main.ml";
      (* Deleting sibling module cleans up .uf/app *)
      Unix.unlink "pricing.ml";
      write "functions.ml"
        {|type req = { seats : int }
type resp = { cents : int }

let%universal quote : req -> (resp, string) result =
 fun r -> Ok { cents = r.seats * 42 }
[@@description "Quote seats directly."]
[@@scope "billing:quote"]
|};
      ignore (cli [ "build" ]);
      assert (not (Sys.file_exists ".uf/app/pricing.ml"));
      let r3 = cli [ "run"; "quote"; "--seats"; "2" ] |> json in
      eq (field r3 "cents") (`Int 84))

let test_local_dune_library () =
  let repo = mktemp "uf-local-lib-" in
  let lib_dir = Filename.concat repo "lib" in
  let uf_dir = Filename.concat repo "uf" in
  Unix.mkdir lib_dir 0o700;
  Unix.mkdir uf_dir 0o700;
  write (Filename.concat repo "dune-project") "(lang dune 3.10)\n(name my_billing)\n";
  write (Filename.concat repo "my_billing.opam") "opam-version: \"2.0\"\n";
  write (Filename.concat lib_dir "dune")
    {|(library
 (name my_billing)
 (public_name my_billing))
|};
  write (Filename.concat lib_dir "billing.ml")
    {|type quote_result = { plan : string; seats : int; monthly_cents : int }

let quote ~plan ~seats =
  if seats <= 0 then Error "seats must be positive"
  else
    let unit_cents = match plan with "pro" -> 2900 | "team" -> 4900 | _ -> 1200 in
    Ok { plan; seats; monthly_cents = unit_cents * seats }
|};
  (* Layout 1: uf/ subdir referencing parent repo ".." *)
  with_dir uf_dir (fun () ->
      write "uf.json"
        {|{
  "libraries": ["my_billing"],
  "local_libraries": [".."]
}
|};
      write "functions.ml"
        {|type quote_in = { plan : string; seats : int }
type quote_out = { plan : string; seats : int; monthly_cents : int }

let%universal quote_invoice : quote_in -> (quote_out, string) result =
 fun q ->
  match My_billing.Billing.quote ~plan:q.plan ~seats:q.seats with
  | Error msg -> Error msg
  | Ok r -> Ok { plan = r.plan; seats = r.seats; monthly_cents = r.monthly_cents }
[@@description "Quote a subscription from the local my_billing Dune library."]
[@@scope "billing:quote"]
|};
      ignore (cli [ "key" ]);
      ignore (cli [ "build" ]);
      let tok = cli [ "token"; "sam" ] in
      env "UF_TOKEN" tok;
      let r1 = cli [ "run"; "quote_invoice"; "--plan"; "pro"; "--seats"; "5" ] |> json in
      eq (field r1 "monthly_cents") (`Int 14500);
      (* Edit the library directly — no dune install needed *)
      edit (Filename.concat lib_dir "billing.ml") "2900" "3000";
      ignore (cli [ "build" ]);
      let r2 = cli [ "run"; "quote_invoice"; "--plan"; "pro"; "--seats"; "5" ] |> json in
      eq (field r2 "monthly_cents") (`Int 15000));
  (* Layout 2: uf.json + functions.ml right at repo root referencing "." *)
  with_dir repo (fun () ->
      write "uf.json"
        {|{
  "libraries": ["my_billing"],
  "local_libraries": ["."]
}
|};
      write "functions.ml" (read (Filename.concat uf_dir "functions.ml"));
      ignore (cli [ "key" ]);
      ignore (cli [ "build" ]);
      let tok = cli [ "token"; "sam" ] in
      env "UF_TOKEN" tok;
      let r3 = cli [ "run"; "quote_invoice"; "--plan"; "team"; "--seats"; "2" ] |> json in
      eq (field r3 "monthly_cents") (`Int 9800));
  (* Layout 3: private Dune library folder (no .opam) referenced as "lib" *)
  let priv = mktemp "uf-priv-lib-" in
  let priv_lib = Filename.concat priv "lib" in
  Unix.mkdir priv_lib 0o700;
  write (Filename.concat priv_lib "dune") "(library (name calc))\n";
  write (Filename.concat priv_lib "math.ml") "let double x = x * 2\n";
  with_dir priv (fun () ->
      write "uf.json"
        {|{
  "libraries": ["calc"],
  "local_libraries": ["lib"]
}
|};
      write "functions.ml"
        {|type num = { x : int }
type doubled = { y : int }

let%universal twice : num -> (doubled, string) result =
 fun n -> Ok { y = Calc.Math.double n.x }
[@@description "Double a number using a local private Dune library."]
[@@scope "math:read"]
|};
      ignore (cli [ "key" ]);
      ignore (cli [ "build" ]);
      let tok = cli [ "token"; "sam" ] in
      env "UF_TOKEN" tok;
      let r4 = cli [ "run"; "twice"; "--x"; "21" ] |> json in
      eq (field r4 "y") (`Int 42))

let main () =
  test_multi_file ();
  test_local_dune_library ()
