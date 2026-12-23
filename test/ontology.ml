open Support
open Yojson.Safe.Util

let resolve_ufs_bin rel fallback =
  let candidate = Filename.concat (Filename.dirname root) ("ufs/_build/default/" ^ rel) in
  if Sys.file_exists candidate then candidate else fallback

let main () =
  let recollect_bin =
    match Sys.getenv_opt "UF_RECOLLECT_BIN" with
    | Some s when String.trim s <> "" -> s
    | _ -> resolve_ufs_bin "bin/recollectd.exe" "recollectd"
  in
  let pg_proj_bin = resolve_ufs_bin "applications/postgres/recollect_project.exe" "" in
  let kuzu_bin = resolve_ufs_bin "applications/kuzu/recollect_kuzu.exe" "" in
  let prev_bin = Sys.getenv_opt "UF_RECOLLECT_BIN" in
  env "UF_RECOLLECT_BIN" recollect_bin;
  Fun.protect
    ~finally:(fun () ->
      match prev_bin with
      | Some v -> env "UF_RECOLLECT_BIN" v
      | None -> env "UF_RECOLLECT_BIN" "")
    (fun () ->
      let dir = Filename.temp_file "uf-ontology-" "" in
      Unix.unlink dir;
      let cwd = Sys.getcwd () in
      Fun.protect
        ~finally:(fun () -> Sys.chdir cwd)
        (fun () ->
          ignore (cli [ "init"; "--ontology"; dir ]);
          Sys.chdir dir;
          assert (Sys.file_exists "uf.json");
          assert (Sys.file_exists "functions.ml");
          assert (not (Sys.file_exists "compose.yaml"));
          build ();
          let tok = cli [ "token"; "architect" ] |> String.trim in
          env "UF_TOKEN" tok;
          (* 1. Write pure ontology data: tools, skill, decision_model, bitemporal agent v1 & v2 *)
          let r_t1 =
            cli
              [
                "run"; "register_tool";
                "--name"; "lookup_account";
                "--description"; "Look up account balance";
                "--input-schema-json"; {|{"type":"object","properties":{"id":{"type":"string"}}}|};
                "--scope"; "accounts:read";
                "--source"; "uf:mcp";
                "--valid-from-ms"; "1000";
              ]
            |> json
          in
          eq (field r_t1 "rev") (`Int 1);
          eq (field r_t1 "author") (`String "architect");
          let r_t2 =
            cli
              [
                "run"; "register_tool";
                "--name"; "create_ticket";
                "--description"; "Open support ticket";
                "--input-schema-json"; {|{"type":"object","properties":{"title":{"type":"string"}}}|};
                "--scope"; "tickets:write";
                "--source"; "uf:mcp";
                "--valid-from-ms"; "1000";
              ]
            |> json
          in
          eq (field r_t2 "rev") (`Int 1);
          let r_sk =
            cli
              [
                "run"; "save_skill";
                "--name"; "support_triage";
                "--description"; "Diagnose account and ticket issues";
                "--instructions"; "Verify account state before opening a ticket.";
                "--tools"; {|["lookup_account","create_ticket"]|};
                "--valid-from-ms"; "1000";
              ]
            |> json
          in
          eq (field r_sk "rev") (`Int 1);
          let r_dm =
            cli
              [
                "run"; "save_decision_model";
                "--name"; "escalation_policy";
                "--description"; "Route high-risk tickets to human approval";
                "--tree-json"; {|{"kind":"leaf","label":"escalate","score":0.9}|};
                "--thresholds-json"; {|{"escalate":0.8}|};
                "--evaluator"; "jev-v1";
                "--valid-from-ms"; "1000";
              ]
            |> json
          in
          eq (field r_dm "rev") (`Int 1);
          let r_a1 =
            cli
              [
                "run"; "save_agent";
                "--name"; "triage_agent";
                "--model"; "gpt-4.1-mini";
                "--instructions"; "You are Triage v1.";
                "--tools"; {|[]|};
                "--skills"; {|["support_triage"]|};
                "--decision-models"; {|["escalation_policy"]|};
                "--approval-tools"; {|["create_ticket"]|};
                "--valid-from-ms"; "1000";
                "--valid-to-ms"; "5000";
              ]
            |> json
          in
          eq (field r_a1 "rev") (`Int 1);
          let r_a2 =
            cli
              [
                "run"; "save_agent";
                "--name"; "triage_agent";
                "--model"; "gpt-4.1";
                "--instructions"; "You are Triage v2 (scheduled).";
                "--tools"; {|[]|};
                "--skills"; {|["support_triage"]|};
                "--decision-models"; {|["escalation_policy"]|};
                "--approval-tools"; {|["create_ticket"]|};
                "--valid-from-ms"; "5000";
              ]
            |> json
          in
          eq (field r_a2 "rev") (`Int 2);
          (* 2. Write conversation, run, and messages referencing the ontology *)
          let r_conv =
            cli
              [
                "run"; "start_conversation";
                "--thread-id"; "thread-1";
                "--agent"; "triage_agent";
                "--title"; "Account discrepancy";
              ]
            |> json
          in
          eq (field r_conv "rev") (`Int 1);
          let r_run =
            cli
              [
                "run"; "record_run";
                "--run-id"; "run-1";
                "--thread-id"; "thread-1";
                "--agent"; "triage_agent";
                "--agent-rev"; "1";
                "--status"; "completed";
                "--answer"; "Checked balance and opened ticket.";
                "--skill-name"; "support_triage";
                "--skill-rev"; "1";
                "--tool-name"; "lookup_account";
                "--tool-rev"; "1";
                "--decision-model-name"; "escalation_policy";
                "--decision-model-rev"; "1";
              ]
            |> json
          in
          eq (field r_run "rev") (`Int 1);
          ignore
            (cli
               [
                 "run"; "append_message";
                 "--id"; "m1";
                 "--thread-id"; "thread-1";
                 "--run-id"; "run-1";
                 "--role"; "user";
                 "--content"; "Why is my balance off?";
               ]);
          ignore
            (cli
               [
                 "run"; "append_message";
                 "--id"; "m2";
                 "--thread-id"; "thread-1";
                 "--run-id"; "run-1";
                 "--role"; "assistant";
                 "--content"; "Checked balance and opened ticket.";
               ]);
          (* 3. Bitemporal resolution at T1=2000 (v1) vs T2=6000 (v2) *)
          let res_t1 =
            cli [ "run"; "resolve_agent"; "--name"; "triage_agent"; "--valid-at"; "2000" ] |> json
          in
          eq (field res_t1 "rev") (`Int 1);
          eq (field res_t1 "drifted") (`Bool false);
          has (string res_t1 "effective_instructions") "Triage v1";
          has (string res_t1 "effective_instructions") "Verify account state";
          let tools_t1 = field res_t1 "effective_tools" |> to_list |> List.map to_string in
          assert (tools_t1 = [ "create_ticket"; "lookup_account" ]);
          let res_t2 =
            cli [ "run"; "resolve_agent"; "--name"; "triage_agent"; "--valid-at"; "6000" ] |> json
          in
          eq (field res_t2 "rev") (`Int 2);
          has (string res_t2 "effective_instructions") "Triage v2 (scheduled)";
          (* 4. Upgrade tool to rev 2 -> prove native UFS Changed drift & reverse dependents *)
          let r_t1_v2 =
            cli
              [
                "run"; "register_tool";
                "--name"; "lookup_account";
                "--description"; "Look up account balance with currency";
                "--input-schema-json";
                {|{"type":"object","properties":{"id":{"type":"string"},"currency":{"type":"string"}}}|};
                "--scope"; "accounts:read";
                "--source"; "uf:mcp";
                "--valid-from-ms"; "1500";
              ]
            |> json
          in
          eq (field r_t1_v2 "rev") (`Int 2);
          let res_drift =
            cli [ "run"; "resolve_agent"; "--name"; "triage_agent"; "--valid-at"; "2000" ] |> json
          in
          eq (field res_drift "drifted") (`Bool true);
          let drift_doc = json (string res_drift "resolved_json") in
          let obs = field drift_doc "ref_observations" |> to_list in
          assert (
            List.exists
              (fun o ->
                field o "status" = `String "changed"
                && field o "target_type" = `String "tool"
                && field o "target_key" = `String "lookup_account"
                && field o "cited_rev" = `Int 1
                && field o "current_rev" = `Int 2)
              obs);
          let deps =
            cli
              [
                "run"; "ontology_dependents";
                "--entity-type"; "tool";
                "--key"; "lookup_account";
                "--valid-at"; "2000";
              ]
            |> json
          in
          let dep_doc = json (string deps "graph_json") in
          let dep_nodes = field dep_doc "nodes" |> to_list in
          assert (List.exists (fun n -> field n "entity_type" = `String "skill" && field n "key" = `String "support_triage") dep_nodes);
          assert (List.exists (fun n -> field n "entity_type" = `String "agent" && field n "key" = `String "triage_agent") dep_nodes);
          (* 5. Verify live PostgreSQL continuous feed export via uf exec *)
          if pg_proj_bin <> "" && Sys.file_exists pg_proj_bin then (
            ignore
              (cli
                 [
                   "exec"; "--"; pg_proj_bin; "--once"; "--out"; "pg_delta.sql";
                   "--feed-cursor"; "pg_cursor.json";
                 ]);
            let delta_sql = read "pg_delta.sql" in
            has delta_sql "BEGIN;";
            has delta_sql "COMMIT;";
            has delta_sql "recollect_feed_cursor";
            has delta_sql "recollect_messages";
            List.iter
              (fun tbl -> has delta_sql tbl)
              [
                "recollect_entity_tool";
                "recollect_entity_skill";
                "recollect_entity_decision_model";
                "recollect_entity_agent";
                "recollect_entity_conversation";
                "recollect_entity_run";
                "recollect_entity_message";
              ];
            ignore
              (cli [ "exec"; "--"; pg_proj_bin; "--rebuild"; "--out"; "pg_rebuild.sql" ]);
            has (read "pg_rebuild.sql") "DELETE FROM recollect_feed_cursor");
          (* 6. Verify live KuzuDB graph export via uf exec *)
          if kuzu_bin <> "" && Sys.file_exists kuzu_bin then (
            ignore
              (cli
                 [
                   "exec"; "--"; kuzu_bin; "--out-dir"; "kuzu_out";
                   "--valid-at"; "9999999999999";
                 ]);
            assert (Sys.file_exists "kuzu_out/load.cypher");
            assert (Sys.file_exists "kuzu_out/manifest.json");
            let cypher = read "kuzu_out/load.cypher" in
            List.iter
              (fun et -> has cypher ("nodes_" ^ et ^ ".csv"))
              [ "tool"; "skill"; "decision_model"; "agent"; "conversation"; "run"; "message" ];
            List.iter
              (fun ek -> has cypher ek)
              [ "uses_skill"; "uses_tool"; "uses_decision_model"; "uses_agent";
                "in_conversation"; "executed_agent"; "produced_by_run" ];
            let obs_csv = read "kuzu_out/observations.csv" in
            has obs_csv "changed";
            has obs_csv "lookup_account")))
