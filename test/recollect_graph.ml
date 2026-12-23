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
      let dir = Filename.temp_file "uf-recollect-graph-" "" in
      Unix.unlink dir;
      let cwd = Sys.getcwd () in
      Fun.protect
        ~finally:(fun () -> Sys.chdir cwd)
        (fun () ->
          ignore (cli [ "init"; "--conversations"; dir ]);
          Sys.chdir dir;
          (* Pure JSON-only, domain-agnostic ontology writes using pin_latest *)
          write "batch1.json"
            {|{
  "atomic": true,
  "events": [
    {
      "schema": "infra:service@1",
      "author": "ops",
      "entity_type": "service",
      "key": "billing",
      "valid_from_ms": 1000,
      "payload": {"tier": "critical", "owner": "payments"}
    },
    {
      "schema": "infra:policy@1",
      "author": "ops",
      "entity_type": "policy",
      "key": "sla-gold",
      "valid_from_ms": 1000,
      "valid_to_ms": 5000,
      "refs": [{"edge_kind": "governs", "target_type": "service", "target_key": "billing", "pin_latest": true}],
      "payload": {"p99_ms": 100}
    },
    {
      "schema": "infra:runbook@1",
      "author": "ops",
      "entity_type": "runbook",
      "key": "billing-failover",
      "valid_from_ms": 1000,
      "refs": [{"edge_kind": "implements", "target_type": "policy", "target_key": "sla-gold", "pin_latest": true}],
      "payload": {"steps": ["drain", "failover"]}
    },
    {
      "schema": "infra:policy@1",
      "author": "ops",
      "entity_type": "policy",
      "key": "sla-gold",
      "valid_from_ms": 5000,
      "refs": [{"edge_kind": "governs", "target_type": "service", "target_key": "billing", "pin_latest": true}],
      "payload": {"p99_ms": 50}
    }
  ]
}|};
          let r1 = cli [ "recollect"; "apply"; "batch1.json" ] |> json in
          eq (field r1 "committed") (`Int 4);
          (* Bitemporal graph queries at T1=2000 (p99=100) vs T2=6000 (p99=50) *)
          let g_t1 = cli [ "recollect"; "graph"; "policy"; "sla-gold"; "--valid-at"; "2000" ] |> json in
          eq (field g_t1 "found") (`Bool true);
          eq (field (field g_t1 "seed") "rev") (`Int 1);
          eq (field g_t1 "ref_observations") (`List []);
          let g_t2 = cli [ "recollect"; "graph"; "policy"; "sla-gold"; "--valid-at"; "6000" ] |> json in
          eq (field (field g_t2 "seed") "rev") (`Int 2);
          (* Upgrade service/billing to rev 2 -> prove native UFS drift & reverse dependents *)
          write "upgrade.json"
            {|{
  "schema": "infra:service@1",
  "author": "ops",
  "entity_type": "service",
  "key": "billing",
  "expected_rev": 1,
  "valid_from_ms": 1500,
  "payload": {"tier": "critical", "owner": "payments", "region": "multi"}
}|};
          let r2 = cli [ "recollect"; "apply"; "upgrade.json" ] |> json in
          eq (field r2 "rev") (`Int 2);
          let g_drift = cli [ "recollect"; "graph"; "policy"; "sla-gold"; "--valid-at"; "2000" ] |> json in
          let obs = field g_drift "ref_observations" |> to_list in
          assert (
            List.exists
              (fun o ->
                field o "status" = `String "changed"
                && field o "target_key" = `String "billing"
                && field o "cited_rev" = `Int 1
                && field o "current_rev" = `Int 2)
              obs);
          let g_in =
            cli [ "recollect"; "graph"; "service"; "billing"; "--direction"; "in"; "--valid-at"; "2000" ]
            |> json
          in
          let nodes = field g_in "nodes" |> to_list in
          assert (List.exists (fun n -> field n "entity_type" = `String "policy" && field n "key" = `String "sla-gold") nodes);
          (* Verify generic Postgres & Kuzu export via uf exec *)
          if pg_proj_bin <> "" && Sys.file_exists pg_proj_bin then (
            ignore
              (cli [ "exec"; "--"; pg_proj_bin; "--once"; "--out"; "pg_delta.sql"; "--feed-cursor"; "pg_cur.json" ]);
            let sql = read "pg_delta.sql" in
            List.iter (has sql)
              [ "BEGIN;"; "COMMIT;"; "recollect_entity_service"; "recollect_entity_policy";
                "recollect_entity_runbook"; "recollect_feed_cursor" ]);
          if kuzu_bin <> "" && Sys.file_exists kuzu_bin then (
            ignore (cli [ "exec"; "--"; kuzu_bin; "--out-dir"; "kuzu_out"; "--valid-at"; "2000" ]);
            let cypher = read "kuzu_out/load.cypher" in
            List.iter (has cypher)
              [ "nodes_service.csv"; "nodes_policy.csv"; "nodes_runbook.csv"; "governs" ];
            has (read "kuzu_out/observations.csv") "changed")))
