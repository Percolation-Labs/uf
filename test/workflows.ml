open Support

let submit ?(name = "report") key amounts strict =
  local
    ~body:
      (`Assoc [ ("amounts", `List (List.map (fun i -> `Int i) amounts)); ("strict", `Bool strict) ])
    name [ "--key"; key ]
  |> Execution.id

let expire job =
  ignore (sql ("update uf.tasks set lease_until=now() where lease=" ^ q (string job "lease")))

let stale job =
  ignore
    (sql ~deny:true
       ("select api.uf_finish("
       ^ q (string job "run_id")
       ^ ","
       ^ q (string job "lease")
       ^ ",'done','{}')"))

let expand job =
  finish ~outcome:"expand" job (`Assoc [ ("revision", field job "step"); ("tasks", `List []) ])

let replay () =
  let ref = submit ~name:"ordered" "order" [ 7; 4; 1 ] true in
  assert (submit ~name:"ordered" "order" [ 7; 4; 1 ] true = ref);
  ignore (work ());
  let a = claim ref in
  let b = claim ref in
  assert (field a "node" <> field b "node");
  eq (claim ref) (`Assoc []);
  ignore (finish b (field b "input"));
  let plan = claim ref in
  expire a;
  ignore (expand plan);
  let retry = claim ref in
  assert (field retry "node" = field a "node" && field retry "lease" <> field a "lease");
  stale a;
  ignore (finish retry (field retry "input"));
  let result = drain ref in
  eq (field result "result") (json {|{"values":[7,4,1]}|});
  assert (
    List.sort compare (List.map (fun t -> field t "attempts") (list result "tasks"))
    = [ `Int 1; `Int 1; `Int 2 ]);
  let ref = submit ~name:"ordered" "race" [ 3; 7 ] true in
  ignore (work ());
  let a = claim ref in
  let b = claim ref in
  ignore (finish a (field a "input"));
  let snapshot = claim ref in
  ignore (finish b (field b "input"));
  assert (string (expand snapshot) "state" = "queued");
  eq (field (drain ref) "result") (json {|{"values":[3,7]}|});
  stale b

let outcomes () =
  eq
    (field (drain (submit "empty" [] false)) "result")
    (json {|{"count":0,"rejected":0,"total":0}|});
  let strict = drain (submit "strict" [ 4; -1 ] true) in
  assert (string strict "error" = "rejected_input");
  assert (not (List.exists (fun t -> string t "operation" = "summarise") (list strict "tasks")));
  assert (
    string (drain (submit "large" (List.init 129 (fun _ -> 1)) false)) "error" = "invalid_plan");
  assert (
    string (drain (submit "overflow" [ max_int; max_int; max_int ] false)) "error"
    = "rejected_input");
  let ref = submit "partial" [ 2; 4; -3; 6 ] false in
  let rec complete remaining =
    if string (status ref) "state" <> "succeeded" then (
      assert (remaining > 0);
      ignore (run (Lwt.all (List.init 4 (fun _ -> command [ uf; "worker"; "--once" ]))));
      complete (remaining - 1))
  in
  complete 15;
  let result = status ref in
  eq (field result "result") (json {|{"total":12,"count":4,"rejected":1}|});
  let joins = List.filter (fun t -> string t "operation" = "summarise") (list result "tasks") in
  assert (List.length joins = 1 && List.length (list (List.hd joins) "depends_on") = 5);
  let ref = local ~body:(json {|{"amount":3}|}) "diamond" [ "--key"; "diamond" ] |> Execution.id in
  let s = drain ref in
  eq (field s "result") (json {|{"amount":6}|});
  assert (List.length (list s "tasks") = 5)

let distributed () =
  let ref =
    local
      ~body:(json {|{"amount":10,"workers":[],"pids":[]}|})
      "distributed_chain" [ "--key"; "chain" ]
    |> Execution.id
  in
  List.iteri
    (fun index name ->
      env "UF_TEST_WORKER" name;
      let rec step n =
        assert (n > 0);
        ignore (work ());
        if
          List.length
            (List.filter (fun t -> string t "state" = "succeeded") (list (status ref) "tasks"))
          <> index + 1
        then step (n - 1)
      in
      step 5)
    [ "chain-a"; "chain-b"; "chain-c" ];
  let answer = field (drain ref) "result" in
  assert (field answer "amount" = `Int 13);
  eq (field answer "workers") (json {|["chain-a","chain-b","chain-c"]|});
  assert (List.length (List.sort_uniq compare (list answer "pids")) = 3);
  let ref = submit ~name:"distributed_map" "distributed" [ 10; 20; 30; 40; 50; 60 ] false in
  ignore (work ());
  Unix.mkdir "barrier" 0o700;
  env "UF_TEST_BARRIER" (Sys.getcwd () ^ "/barrier");
  let procs =
    List.map
      (fun name ->
        env "UF_TEST_WORKER" name;
        spawn [ uf; "worker" ])
      [ "map-a"; "map-b"; "map-c" ]
  in
  let result =
    Fun.protect
      ~finally:(fun () ->
        write "barrier/release" "";
        List.iter stop procs)
      (fun () ->
        wait (fun () -> Array.length (Sys.readdir "barrier") >= 2);
        let tasks = list (status ref) "tasks" in
        assert (List.length (List.filter (fun t -> string t "state" = "running") tasks) = 2);
        assert (List.length (List.filter (fun t -> string t "state" = "queued") tasks) = 4);
        assert (not (List.exists (fun t -> string t "operation" = "reduce_parts") tasks));
        write "barrier/release" "";
        wait (fun () -> List.mem (string (status ref) "state") [ "succeeded"; "failed" ]);
        status ref)
  in
  let answer = field result "result" in
  assert (field answer "total" = `Int 216);
  let items = list answer "items" in
  eq (`List (List.map (fun p -> field p "amount") items)) (json "[11,21,31,41,51,61]");
  assert (
    List.length (List.sort_uniq compare (List.map (fun p -> List.hd (list p "pids")) items)) >= 2);
  assert (List.for_all (fun t -> field t "attempts" = `Int 1) (list result "tasks"))

let recovery () =
  let full = Sys.getenv "UF_TOKEN" in
  env "UF_TOKEN" (token ~scopes:"reports:run" ());
  has
    (cli ~body:(json {|{"amount":4}|}) ~deny:true [ "call"; "fallback"; "--key"; "forbidden" ])
    "403";
  env "UF_TOKEN" full;
  let ref = local ~body:(json {|{"amount":4}|}) "fallback" [ "--key"; "recover" ] |> Execution.id in
  ignore (work ());
  ignore (work ());
  ignore (sql ("update uf.tasks set due=now() where run_id=" ^ q ref));
  let s = drain ref in
  eq (field s "result") (json {|{"amount":0}|});
  assert (not (contains (text s) "private"));
  let ref = submit "revoke" [ 2; 5 ] false in
  ignore (work ());
  let job = claim ref in
  ignore (sql "delete from uf.grants where fn='price'");
  assert (string (finish job (field job "input")) "state" = "failed");
  has (cli ~deny:true [ "status"; ref ]) "403";
  assert (
    sql ("select count(*) from uf.tasks where run_id=" ^ q ref ^ " and state<>'cancelled'") = "0")

let main () =
  with_project ~db:true "workflows" (fun () ->
      let original = read "functions.ml" in
      write "functions.ml" (replace original "count_lines b in" "count_lines items in");
      has (cli ~deny:true [ "build" ]) "Error";
      write "functions.ml" (original ^ fixture "workflows");
      List.iter
        (fun n -> grant n "reports:run")
        [
          "fallback";
          "ordered";
          "diamond";
          "stamp";
          "reduce_parts";
          "distributed_chain";
          "distributed_map";
        ];
      grant "unstable" "external:read reports:run";
      build ();
      login ();
      replay ();
      outcomes ();
      distributed ();
      recovery ())
