open Support
open Yojson.Safe.Util

let counts queue ready active cleanup =
  let s = cli [ "queue-stats"; "--queue"; queue ] |> json in
  List.iter
    (fun (k, n) -> assert (field s k = `Int n))
    [ ("runnable", ready); ("running", active); ("cleanup", cleanup) ];
  assert (to_number (field s "oldest_wait_seconds") >= 0.);
  s

let count queue ready = ignore (counts queue ready 0 0)
let work queue = work ~queue ()

let main () =
  with_project ~db:true "platform" (fun () ->
      let source = fixture "queues" in
      write "functions.ml" source;
      build ();
      let build_id = string (load ".uf/events.json") "build" in
      List.iter
        (fun bad ->
          write "functions.ml"
            (replace source "[@@queue \"gpu\"]" (Printf.sprintf "[@@queue %S]" bad));
          ignore (cli ~deny:true [ "build" ]))
        [ "GPU!"; ""; String.make 65 'x' ];
      write "functions.ml" source;
      build ();
      ignore (sql (read "platform.sql"));
      ignore (sql (read "topics.sql"));
      List.iter
        (fun n -> grant n "jobs:run")
        [
          "double";
          "increment";
          "reduce";
          "chain";
          "mapped";
          "scheduled";
          "held";
          "slow";
          "received";
        ];
      let pub =
        List.find
          (fun j -> string j "name" = "publish_number")
          (to_list (load ".uf/functions.json"))
      in
      grant "publish_number" (string pub "scope");
      login ();
      ignore (cli [ "subscriptions"; "activate"; "--subject"; "sam" ]);
      let ref = local ~body:(json {|{"value":3}|}) "chain" [ "--key"; "chain" ] |> Execution.id in
      count "control" 1;
      count "cpu" 0;
      eq (work "default") (`Assoc []);
      eq (work "gpu") (`Assoc []);
      ignore (work "control");
      count "control" 0;
      count "cpu" 1;
      eq (work "gpu") (`Assoc []);
      ignore (work "cpu");
      count "control" 1;
      count "gpu" 0;
      ignore (work "control");
      count "gpu" 1;
      eq (work "cpu") (`Assoc []);
      ignore (work "gpu");
      ignore (work "control");
      eq (field (status ref) "result") (json {|{"value":7}|});
      let ref =
        local ~body:(json {|{"values":[3,1,2]}|}) "mapped" [ "--key"; "map" ] |> Execution.id
      in
      ignore (work "control");
      count "cpu" 2;
      let claim () = json (sql ("select api.uf_claim(" ^ q build_id ^ ",'cpu')")) in
      let first = claim () in
      ignore (counts "cpu" 1 1 0);
      let second = claim () in
      ignore (counts "cpu" 0 2 0);
      eq (claim ()) (`Assoc []);
      let finish job =
        ignore
          (finish job (`Assoc [ ("value", `Int (2 * to_int (field (field job "input") "value"))) ]))
      in
      finish second;
      ignore (work "control");
      ignore (counts "cpu" 1 1 0);
      ignore (work "cpu");
      ignore (work "control");
      finish first;
      ignore (work "control");
      count "gpu" 1;
      ignore (work "gpu");
      ignore (work "control");
      eq (field (status ref) "result") (json {|{"total":12,"values":[6,2,4]}|});
      let ref =
        local ~body:(json {|{"value":4}|}) "scheduled"
          [ "--key"; "future"; "--at"; string_of_int (int_of_float (Unix.time ()) + 600) ]
        |> Execution.id
      in
      count "network" 0;
      eq (work "network") (`Assoc []);
      ignore (sql ("update uf.runs set due=now()-interval '3 seconds' where id=" ^ q ref));
      assert (to_number (field (counts "network" 1 0 0) "oldest_wait_seconds") >= 3.);
      ignore (work "network");
      let ref = local ~body:(json {|{"value":1}|}) "held" [ "--key"; "held" ] |> Execution.id in
      count "cpu" 0;
      ignore (cli [ "approve"; ref ]);
      count "cpu" 1;
      ignore (work "cpu");
      for i = 1 to 2 do
        ignore
          (cli
             [
               "submit";
               "--topic";
               "numbers";
               "--idempotency-key";
               string_of_int i;
               "--input";
               "{\"value\":1}";
             ])
      done;
      count "cpu" 1;
      ignore (work "cpu");
      count "cpu" 1;
      ignore (work "cpu");
      count "cpu" 0;
      let ref = local ~body:(json {|{"value":1}|}) "slow" [ "--key"; "lost" ] |> Execution.id in
      env "UF_QUEUE_TEST_BLOCK" (Sys.getcwd () ^ "/release");
      let p = spawn [ uf; "worker"; "--once"; "--queue"; "network" ] in
      wait (fun () -> Sys.file_exists "release.started");
      ignore (counts "network" 0 1 0);
      let lease = sql ("select lease from uf.runs where id=" ^ q ref) in
      p#kill Sys.sigkill;
      ignore (run p#status);
      write "release" "";
      ignore (sql ("update uf.runs set lease_until=now()-interval '1 second' where id=" ^ q ref));
      count "network" 1;
      ignore (work "network");
      assert (string (status ref) "state" = "succeeded");
      ignore (sql ~deny:true ("select api.uf_finish(" ^ q ref ^ "," ^ q lease ^ ",'done','{}')"));
      let ref = local ~body:(json {|{"value":1}|}) "slow" [ "--key"; "revoked" ] |> Execution.id in
      ignore (sql "delete from uf.grants where fn='slow'");
      ignore (counts "network" 0 0 1);
      ignore (work "network");
      count "network" 0;
      assert (sql ("select state from uf.runs where id=" ^ q ref) = "failed");
      assert (
        sql
          ("set role uf_metrics; select runnable+running+cleanup from uf.queue_metrics("
         ^ q build_id ^ ",'cpu')")
        = "0");
      ignore (sql ~deny:true "set role uf_metrics; select * from uf.runs");
      ignore (sql ~deny:true "set role uf_metrics; select api.uf_claim('x','cpu')");
      assert (sql "select runnable from uf.queue_metrics('different-build','control')" = "0"))
