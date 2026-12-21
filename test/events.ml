open Support
open Yojson.Safe.Util

let publish ?(cents = 12000) key =
  cli
    [
      "submit";
      "--topic";
      "payments.received";
      "--idempotency-key";
      key;
      "--input";
      text (`Assoc [ ("payment_id", `String key); ("cents", `Int cents) ]);
    ]
  |> json

let subscriptions () = cli [ "subscriptions" ] |> json |> to_list
let lane name = List.find (fun j -> string j "name" = name) (subscriptions ())
let drained () = List.for_all (fun s -> field s "lag" = `String "0") (subscriptions ())
let parked () = field (lane "ledger.record") "head"

let await state =
  wait (fun () ->
      let h = parked () in
      h <> `Null && field h "state" = `String state)

let main () =
  with_project ~db:true "events" (fun () ->
      let original =
        read "functions.ml" |> fun s ->
        replace s " fun p -> if p.cents"
          " fun p -> if p.payment_id = \"hold\" then (Out_channel.with_open_text \"held\" (fun _ \
           -> ()); while not (Sys.file_exists \"release\") do Unix.sleepf 0.02 done); if p.cents"
        |> fun s ->
        replace s "payment_ref = p.payment_id"
          "payment_ref = (if p.payment_id = \"huge\" then String.make 9000 'x' else p.payment_id)"
      in
      List.iter
        (fun (source, error) ->
          write "functions.ml" source;
          has (cli ~deny:true [ "build" ]) error)
        [
          (replace original "@@subscribe payment_topic" "@@subscribe recorded_topic", "Topic.t");
          (replace original "\"audit.record\"" "\"ledger.record\"", "Duplicate subscription");
          (replace original "@@execution Durable" "@@execution Immediate", "requires Durable");
        ];
      write "functions.ml" original;
      build ();
      login ();
      ignore (sql (read "platform.sql"));
      ignore (sql (read "topics.sql"));
      ignore (cli [ "subscriptions"; "activate"; "--subject"; "consumer" ]);
      let first = publish "one" in
      (* Reapplying both schemas must preserve an already accepted publication. *)
      ignore (sql (read "platform.sql"));
      ignore (sql (read "topics.sql"));
      let command =
        [
          uf;
          "submit";
          "--topic";
          "payments.received";
          "--idempotency-key";
          "one";
          "--input";
          "{\"payment_id\":\"one\",\"cents\":12000}";
        ]
      in
      List.iter
        (fun raw -> eq (json raw) first)
        (run (Lwt.all (List.init 8 (fun _ -> Support.command command))));
      has
        (cli ~deny:true
           [
             "submit";
             "--topic";
             "payments.received";
             "--idempotency-key";
             "one";
             "--input";
             "{\"payment_id\":\"changed\",\"cents\":1}";
           ])
        "409";
      assert (sql "select count(*) from uf.deliveries" = "2");
      has
        (cli ~deny:true
           [
             "submit";
             "--topic";
             "payments.received";
             "--idempotency-key";
             "oversize";
             "--input";
             text (`Assoc [ ("payment_id", `String (String.make 9000 'x')); ("cents", `Int 1) ]);
           ])
        "422";
      with_server (fun base n _ ->
          sleep 0.3;
          assert (field (lane "ledger.record") "completed" = `String "0");
          assert (
            code (post base "publish_payment" (json {|{"payment_id":"missing","cents":1}|})) = 400);
          assert (
            not
              (Visibility.denied
                 (tool base "publish_payment"
                    (json {|{"payment_id":"mcp","cents":1,"idempotency_key":"mcp"}|}))));
          has
            (Wire.call ~headers:(bearer ()) (n + 1) "Publish_payment"
               "submit {input {payment_id:\"grpc\" cents:1} idempotency_key:\"grpc\"}")
            "event_id");
      let build_id = string (lane "ledger.record") "build" in
      let claim () = json (sql ("select api.uf_claim(" ^ q build_id ^ ")")) in
      let job = claim () in
      let job =
        if string job "operation" = "audit" then (
          ignore (finish job (json {|{"recorded":"one"}|}));
          claim ())
        else job
      in
      assert (string job "operation" = "record");
      ignore
        (sql ~deny:true
           ("select api.uf_finish("
           ^ q (string job "run_id")
           ^ ","
           ^ q (string job "lease")
           ^ ",'done','{}')"));
      let output =
        List.find
          (fun j -> string j "name" = "publish_recorded")
          (load ".uf/functions.json" |> to_list)
      in
      let value = json {|{"payment_ref":"one","amount":12000}|} in
      let outputs =
        `List
          [
            `Assoc
              [
                ("topic", field output "topic");
                ("publisher", field output "name");
                ("scope", field output "scope");
                ("payload", value);
              ];
          ]
      in
      let statement =
        "select api.uf_finish("
        ^ q (string job "run_id")
        ^ ","
        ^ q (string job "lease")
        ^ ",'done',"
        ^ q (text value)
        ^ ","
        ^ q (text outputs)
        ^ ")"
      in
      ignore
        (sql
           {|create function uf.fail_completion() returns trigger language plpgsql as $$
    begin if new.state='succeeded' and new.lane='ledger.record' then raise exception 'injected completion failure';end if;return new;end $$;
    create trigger fail_completion before update on uf.runs for each row execute function uf.fail_completion()|});
      has (sql ~deny:true statement) "injected completion failure";
      assert (sql "select count(*) from uf.publications where topic='payments.recorded'" = "0");
      assert (field (lane "ledger.record") "completed" = `String "0");
      assert (sql ("select state from uf.runs where id=" ^ q (string job "run_id")) = "running");
      ignore (sql "drop trigger fail_completion on uf.runs;drop function uf.fail_completion()");
      ignore
        (sql
           ("update uf.runs set lease_until=now()-interval '1 second' where id="
           ^ q (string job "run_id")));
      with_server ~consumers:2 (fun _ _ _ ->
          with_server ~consumers:2 (fun _ _ _ ->
              await "failed";
              ignore (cli [ "retry"; string job "run_id" ]);
              wait drained;
              assert (
                sql "select count(*) from uf.publications where topic='payments.recorded'" = "3");
              let completed = field (lane "ledger.record") "completed" in
              ignore (cli [ "subscriptions"; "activate"; "--subject"; "consumer" ]);
              assert (field (lane "ledger.record") "completed" = completed);
              ignore (publish ~cents:(-1) "negative");
              ignore (publish "after");
              await "rejected";
              wait (fun () -> field (lane "audit.record") "lag" = `String "0");
              eq (field (parked ()) "domain_error") (json {|{"error":"Negative payment"}|});
              ignore (cli [ "skip"; string (parked ()) "run_id" ]);
              wait drained;
              ignore
                (sql "delete from uf.grants where subject='consumer' and fn='publish_recorded'");
              ignore (publish "revoked");
              await "failed";
              assert (string (parked ()) "error" = "revoked");
              ignore
                (sql
                   "insert into uf.grants \
                    values('consumer','publish_recorded','topic:payments.recorded:publish')");
              ignore (cli [ "retry"; string (parked ()) "run_id" ]);
              wait drained;
              ignore (publish "huge");
              ignore (publish "after-huge");
              await "failed";
              assert (string (parked ()) "error" = "output_rejected");
              ignore (cli [ "skip"; string (parked ()) "run_id" ]);
              wait drained));
      ignore (publish "hold");
      with_server ~consumers:1 (fun _ _ p ->
          wait (fun () -> Sys.file_exists "held");
          ignore (publish "drain-next");
          p#kill Sys.sigterm;
          sleep 0.2;
          assert (alive p);
          write "release" "";
          assert (run p#status = Unix.WEXITED 0);
          assert (string (parked ()) "state" = "queued"));
      with_server ~consumers:2 (fun _ _ _ -> wait drained);
      ignore (cli [ "subscriptions"; "retire"; "audit.record" ]);
      assert (field (lane "audit.record") "active" = `Bool false))
