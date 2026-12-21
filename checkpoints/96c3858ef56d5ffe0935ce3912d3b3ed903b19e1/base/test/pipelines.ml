open Support
open Yojson.Safe.Util

let preview ?(deny = false) n size =
  cli ~deny ~body:(`Assoc [ ("n", `Int n); ("size", `Int size) ]) [ "preview"; "expand" ]

let main () =
  with_project ~db:true "events" (fun () ->
      let source = fixture "pipelines" in
      write "functions.ml" source;
      build ();
      eq (json (preview 0 0)) (json {|{"outputs":[]}|});
      assert (List.length (list (json (preview 128 0)) "outputs") = 128);
      List.iter
        (fun (n, size, error) -> has (preview ~deny:true n size) error)
        [
          (129, 0, "128");
          (129, -2, "128");
          (1, 8192, "8 KiB");
          (100, 1000, "64 KiB");
          (2, -1, "callback failed");
        ];
      eq (json (preview 3 (-2))) (json {|{"outputs":[]}|});
      has
        (cli ~body:(json {|{"n":"wrong"}|}) ~deny:true [ "preview"; "expand" ])
        "Invalid arguments";
      List.iter
        (fun (bad, error) ->
          write "functions.ml" bad;
          has (cli ~deny:true [ "build" ]) error)
        [
          (replace source "publish output_topic" "publish input_topic", "Error");
          (replace source "[@@subscription \"expand\"]" "", "subscription");
          (source ^ "\n[@@emit output_topic]", "Unsupported pipeline attribute");
          ( replace source "publish output_topic"
              "map (fun _ -> {n=1;size=0}) |> publish input_topic",
            "Cyclic" );
        ];
      write "functions.ml" source;
      build ();
      grant "publish_input" "topic:input:publish";
      ignore
        (sql
           "insert into uf.grants values \
            ('consumer','expand','pipeline:expand'),('consumer','publish_output','topic:output:publish')");
      ignore (cli [ "subscriptions"; "activate"; "--subject"; "consumer" ]);
      login ();
      let manifest = load ".uf/events.json" in
      let publish key n =
        cli
          [
            "submit";
            "--topic";
            "input";
            "--idempotency-key";
            key;
            "--input";
            text (`Assoc [ ("n", `Int n); ("size", `Int 0) ]);
          ]
      in
      let first = publish "one" 3 in
      assert (publish "one" 3 = first);
      let claim () = json (sql ("select api.uf_claim(" ^ q (string manifest "build") ^ ")")) in
      let job = claim () in
      let publisher =
        List.find (fun j -> string (field j "topic") "name" = "output") (list manifest "topics")
      in
      let values = list (json (preview 3 0)) "outputs" in
      let output value = `Assoc (("payload", value) :: to_assoc publisher) in
      let statement outputs =
        "select api.uf_finish("
        ^ q (string job "run_id")
        ^ ","
        ^ q (string job "lease")
        ^ ",'done',"
        ^ q (text (`Assoc [ ("outputs", `List values) ]))
        ^ ","
        ^ q (text (`List outputs))
        ^ ")"
      in
      let outputs = List.map output values in
      ignore
        (sql
           {|create function uf.fail_output() returns trigger language plpgsql as $$
    begin if new.topic='output' and new.payload->>'value'='1' then raise exception 'injected failure';end if;return new;end $$;
    create trigger fail_output before insert on uf.publications for each row execute function uf.fail_output()|});
      has (sql ~deny:true (statement outputs)) "injected failure";
      assert (sql "select count(*) from uf.publications where topic='output'" = "0");
      assert (sql "select completed from uf.lanes where id='expand'" = "0");
      assert (sql ("select state from uf.runs where id=" ^ q (string job "run_id")) = "running");
      ignore (sql "drop trigger fail_output on uf.publications;drop function uf.fail_output()");
      ignore (sql ~deny:true (statement (List.concat (List.init 43 (fun _ -> outputs)))));
      ignore
        (sql ~deny:true
           (statement
              (List.init 100 (fun n ->
                   output (`Assoc [ ("value", `Int n); ("text", `String (String.make 1000 'x')) ])))));
      assert (string (json (sql (statement outputs))) "state" = "succeeded");
      ignore (sql ~deny:true (statement outputs));
      assert (
        sql
          "select string_agg(payload->>'value',',' order by position) from uf.publications where \
           topic='output'"
        = "0,1,2");
      assert (
        sql
          "select count(distinct request_key) from uf.publications where topic='output' and cause \
           is not null"
        = "3");
      ignore (publish "zero" 0);
      ignore (work ());
      assert (sql "select completed from uf.lanes where id='expand'" = "2");
      ignore (publish "two" 2);
      ignore (work ());
      let before = cli [ "subscriptions" ] in
      ignore (preview 4 0);
      assert (cli [ "subscriptions" ] = before);
      assert (sql "select count(*) from uf.publications where topic='output'" = "5");
      ignore (publish "lost" 2);
      let lost = claim () in
      ignore
        (sql
           ("update uf.runs set lease_until=now()-interval '1 second' where id="
           ^ q (string lost "run_id")));
      ignore (work ());
      ignore (cli [ "retry"; string lost "run_id" ]);
      ignore (work ());
      assert (sql "select count(*) from uf.publications where topic='output'" = "7"))
