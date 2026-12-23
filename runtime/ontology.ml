open Lwt.Syntax

type tool_record = {
  name : string;
  description : string;
  input_schema : Yojson.Safe.t;
  contract : string;
  scope : string;
  source : string;
}
[@@deriving yojson { strict = false }]

type skill_record = {
  name : string;
  description : string;
  instructions : string;
  tools : string list;
}
[@@deriving yojson { strict = false }]

type decision_model_record = {
  name : string;
  description : string;
  tree : Yojson.Safe.t;
  thresholds : Yojson.Safe.t;
  evaluator : string;
}
[@@deriving yojson { strict = false }]

type agent_record = {
  name : string;
  model : string;
  instructions : string;
  tools : string list;
  skills : string list;
  approval_tools : string list;
  decision_models : string list;
  enabled : bool;
  max_steps : int;
  custom_event : string option;
}
[@@deriving yojson { strict = false }]

type conversation_record = {
  thread_id : string;
  agent : string;
  title : string;
  archived : bool;
  active_run_id : string option;
  pending : Yojson.Safe.t option;
}
[@@deriving yojson { strict = false }]

type run_record = {
  run_id : string;
  thread_id : string;
  agent : string;
  agent_rev : int64;
  status : string;
  answer : string option;
  pending : Yojson.Safe.t option;
  decision : Yojson.Safe.t option;
  trace_id : string;
  fingerprint : string;
}
[@@deriving yojson { strict = false }]

type message_record = {
  id : string;
  thread_id : string;
  run_id : string;
  role : string;
  content : string option;
  tool_call_id : string option;
  name : string option;
}
[@@deriving yojson { strict = false }]

let tool_log =
  Recollect.Log.define ~name:"tool" ~version:1 ~encode:tool_record_to_yojson
    ~decode:tool_record_of_yojson ()

let skill_log =
  Recollect.Log.define ~name:"skill" ~version:1 ~encode:skill_record_to_yojson
    ~decode:skill_record_of_yojson ()

let decision_model_log =
  Recollect.Log.define ~name:"decision_model" ~version:1 ~encode:decision_model_record_to_yojson
    ~decode:decision_model_record_of_yojson ()

let agent_log =
  Recollect.Log.define ~name:"agent" ~version:1 ~encode:agent_record_to_yojson
    ~decode:agent_record_of_yojson ()

let conversation_log =
  Recollect.Log.define ~name:"conversation" ~version:1 ~encode:conversation_record_to_yojson
    ~decode:conversation_record_of_yojson ()

let run_log =
  Recollect.Log.define ~name:"run" ~version:1 ~encode:run_record_to_yojson
    ~decode:run_record_of_yojson ()

let message_log =
  Recollect.Log.define ~name:"message" ~version:1 ~encode:message_record_to_yojson
    ~decode:message_record_of_yojson ()

let rec canonical = function
  | `Assoc fields ->
      `Assoc
        (List.sort (fun (a, _) (b, _) -> String.compare a b)
           (List.map (fun (k, v) -> (k, canonical v)) fields))
  | `List items -> `List (List.map canonical items)
  | v -> v

let contract_sha256 json =
  let raw = Yojson.Safe.to_string (canonical json) in
  Digestif.SHA256.(digest_string raw |> to_hex)

let ref_edge ?rev ~edge_kind ~target_type ~target_key () =
  { Recollect.Log.edge_kind; target_type; target_key; target_rev = rev }

let pin_refs ~edge_kind ~target_type log keys =
  let rec loop acc = function
    | [] -> Lwt.return (Ok (List.rev acc))
    | k :: rest -> (
        let* latest = Recollect.Log.latest log ~key:k in
        match latest with
        | Error msg -> Lwt.return (Error (Recollect.Log.Failed msg))
        | Ok None ->
            Lwt.return
              (Error
                 (Recollect.Log.Failed
                    (Printf.sprintf "referenced %s '%s' not found in ontology" target_type k)))
        | Ok (Some entry) ->
            let edge = ref_edge ~rev:entry.rev ~edge_kind ~target_type ~target_key:k () in
            loop (edge :: acc) rest)
  in
  loop [] keys

let save_tool ?expected_rev ?valid_from_ms ?valid_to_ms (t : tool_record) =
  let t =
    if String.trim t.contract = "" then { t with contract = contract_sha256 t.input_schema } else t
  in
  Recollect.Log.append ?expected_rev ?valid_from_ms ?valid_to_ms tool_log ~key:t.name t

let save_skill ?expected_rev ?valid_from_ms ?valid_to_ms ?(extra_refs = []) (s : skill_record) =
  let* pinned = pin_refs ~edge_kind:"uses_tool" ~target_type:"tool" tool_log s.tools in
  match pinned with
  | Error _ as err -> Lwt.return err
  | Ok refs ->
      Recollect.Log.append ?expected_rev ?valid_from_ms ?valid_to_ms ~refs:(refs @ extra_refs)
        skill_log ~key:s.name s

let save_decision_model ?expected_rev ?valid_from_ms ?valid_to_ms ?(refs = [])
    (d : decision_model_record) =
  Recollect.Log.append ?expected_rev ?valid_from_ms ?valid_to_ms ~refs decision_model_log
    ~key:d.name d

let save_agent ?expected_rev ?valid_from_ms ?valid_to_ms ?(extra_refs = []) (a : agent_record) =
  let* skill_refs = pin_refs ~edge_kind:"uses_skill" ~target_type:"skill" skill_log a.skills in
  match skill_refs with
  | Error _ as err -> Lwt.return err
  | Ok srefs -> (
      let* tool_refs = pin_refs ~edge_kind:"uses_tool" ~target_type:"tool" tool_log a.tools in
      match tool_refs with
      | Error _ as err -> Lwt.return err
      | Ok trefs -> (
          let* dm_refs =
            pin_refs ~edge_kind:"uses_decision_model" ~target_type:"decision_model"
              decision_model_log a.decision_models
          in
          match dm_refs with
          | Error _ as err -> Lwt.return err
          | Ok drefs ->
              Recollect.Log.append ?expected_rev ?valid_from_ms ?valid_to_ms
                ~refs:(srefs @ trefs @ drefs @ extra_refs)
                agent_log ~key:a.name a))

let parse_payload node =
  match Yojson.Safe.Util.member "payload" node with
  | `String raw -> ( try Yojson.Safe.from_string raw with _ -> `Null)
  | v -> v

let resolve_agent ?known_at ?valid_at ~name () =
  let+ res =
    Recollect.Log.graph ~direction:"out" ~depth:3 ?known_at ?valid_at ~include_payload:true
      ~entity_type:"agent" ~key:name ()
  in
  match res with
  | Error _ as err -> err
  | Ok doc ->
      let open Yojson.Safe.Util in
      if member "found" doc <> `Bool true then Error ("agent not found in ontology: " ^ name)
      else
        let seed = member "seed" doc in
        let nodes = member "nodes" doc |> to_list in
        let observations = member "ref_observations" doc |> to_list in
        let agent_payload = parse_payload seed in
        let of_type t =
          List.filter (fun n -> member "entity_type" n = `String t) nodes
        in
        let skills = of_type "skill" and tools = of_type "tool" and dms = of_type "decision_model" in
        let base_inst =
          match member "instructions" agent_payload with `String s -> s | _ -> ""
        in
        let skill_insts =
          List.filter_map
            (fun n ->
              match member "instructions" (parse_payload n) with
              | `String s when String.trim s <> "" -> Some s
              | _ -> None)
            skills
        in
        let effective_instructions = String.concat "\n\n" (base_inst :: skill_insts) in
        let effective_tools =
          List.filter_map (fun n -> match member "key" n with `String k -> Some k | _ -> None) tools
          |> List.sort_uniq String.compare
        in
        let drifted =
          List.filter
            (fun o ->
              match member "status" o with
              | `String ("changed" | "retracted" | "unavailable") -> true
              | _ -> false)
            observations
        in
        let summarize n =
          `Assoc
            [
              ("key", member "key" n);
              ("rev", member "rev" n);
              ("lsn", member "lsn" n);
              ("valid_from_ms", member "valid_from_ms" n);
              ("valid_to_ms", member "valid_to_ms" n);
              ("payload", parse_payload n);
            ]
        in
        Ok
          (`Assoc
             [
               ("agent", summarize seed);
               ("effective_instructions", `String effective_instructions);
               ("effective_tools", `List (List.map (fun s -> `String s) effective_tools));
               ("skills", `List (List.map summarize skills));
               ("tools", `List (List.map summarize tools));
               ("decision_models", `List (List.map summarize dms));
               ("ref_observations", `List observations);
               ("drifted", `Bool (drifted <> []));
               ("known_at", member "known_at" doc);
               ("valid_at", member "valid_at" doc);
               ("canonical_hash", member "canonical_hash" doc);
             ])

let dependents ?known_at ?valid_at ~entity_type ~key () =
  Recollect.Log.graph ~direction:"in" ~depth:3 ?known_at ?valid_at ~include_payload:true ~entity_type
    ~key ()

let start_conversation ?valid_from_ms ~thread_id ~agent ~title () =
  let* latest_agent = Recollect.Log.latest agent_log ~key:agent in
  match latest_agent with
  | Error msg -> Lwt.return (Error (Recollect.Log.Failed msg))
  | Ok None -> Lwt.return (Error (Recollect.Log.Failed ("agent not found in ontology: " ^ agent)))
  | Ok (Some a) ->
      let conv =
        { thread_id; agent; title; archived = false; active_run_id = None; pending = None }
      in
      let refs = [ ref_edge ~rev:a.rev ~edge_kind:"uses_agent" ~target_type:"agent" ~target_key:agent () ] in
      Recollect.Log.append ~expected_rev:0L ?valid_from_ms ~refs conversation_log ~key:thread_id conv

let append_message ?expected_rev ?valid_from_ms (m : message_record) =
  let key = m.thread_id ^ "/" ^ m.id in
  let refs =
    [
      ref_edge ~edge_kind:"in_conversation" ~target_type:"conversation" ~target_key:m.thread_id ();
      ref_edge ~edge_kind:"produced_by_run" ~target_type:"run" ~target_key:m.run_id ();
    ]
  in
  Recollect.Log.append ?expected_rev ?valid_from_ms ~refs message_log ~key m

let record_run ?expected_rev ?valid_from_ms ?(skill_revs = []) ?(tool_revs = [])
    ?(decision_model_revs = []) (r : run_record) =
  let refs =
    [
      ref_edge ~edge_kind:"in_conversation" ~target_type:"conversation" ~target_key:r.thread_id ();
      ref_edge ~rev:r.agent_rev ~edge_kind:"executed_agent" ~target_type:"agent" ~target_key:r.agent ();
    ]
    @ List.map
        (fun (k, rev) -> ref_edge ~rev ~edge_kind:"used_skill" ~target_type:"skill" ~target_key:k ())
        skill_revs
    @ List.map
        (fun (k, rev) -> ref_edge ~rev ~edge_kind:"used_tool" ~target_type:"tool" ~target_key:k ())
        tool_revs
    @ List.map
        (fun (k, rev) ->
          ref_edge ~rev ~edge_kind:"used_decision_model" ~target_type:"decision_model"
            ~target_key:k ())
        decision_model_revs
  in
  Recollect.Log.append ?expected_rev ?valid_from_ms ~refs run_log ~key:r.run_id r