open Lwt.Syntax

let err_of_log = function
  | Recollect.Log.Conflict msg -> "conflict: " ^ msg
  | Recollect.Log.Failed msg -> msg

type receipt_out = { key : string; rev : int; lsn : int; author : string }

let to_receipt_out key (r : Recollect.Log.receipt) =
  let author = Option.value (Auth.subject ()) ~default:"local" in
  { key; rev = Int64.to_int r.rev; lsn = Int64.to_int r.lsn; author }

type register_tool_input = {
  name : string;
  description : string;
  input_schema_json : string;
  scope : string;
  source : string;
  valid_from_ms : int option;
}

let%universal register_tool : register_tool_input -> (receipt_out, string) result Lwt.t =
 fun q ->
  let schema = Yojson.Safe.from_string q.input_schema_json in
  let contract = Ontology.contract_sha256 schema in
  let rec_val : Ontology.tool_record =
    {
      name = q.name;
      description = q.description;
      input_schema = schema;
      contract;
      scope = q.scope;
      source = q.source;
    }
  in
  let valid_from_ms = Option.map Int64.of_int q.valid_from_ms in
  let+ res = Ontology.save_tool ?valid_from_ms rec_val in
  Result.map (to_receipt_out q.name) (Result.map_error err_of_log res)
[@@description "Register or update a versioned tool entity in the ontology."]
[@@scope "ontology:write"]

type save_skill_input = {
  name : string;
  description : string;
  instructions : string;
  tools : string list;
  valid_from_ms : int option;
}

let%universal save_skill : save_skill_input -> (receipt_out, string) result Lwt.t =
 fun q ->
  let valid_from_ms = Option.map Int64.of_int q.valid_from_ms in
  let+ res =
    Ontology.save_skill ?valid_from_ms
      { name = q.name; description = q.description; instructions = q.instructions; tools = q.tools }
  in
  Result.map (to_receipt_out q.name) (Result.map_error err_of_log res)
[@@description "Save a versioned skill entity pinning referenced tool revisions."]
[@@scope "ontology:write"]

type save_decision_model_input = {
  name : string;
  description : string;
  tree_json : string;
  thresholds_json : string;
  evaluator : string;
  valid_from_ms : int option;
}

let%universal save_decision_model :
    save_decision_model_input -> (receipt_out, string) result Lwt.t =
 fun q ->
  let valid_from_ms = Option.map Int64.of_int q.valid_from_ms in
  let+ res =
    Ontology.save_decision_model ?valid_from_ms
      {
        name = q.name;
        description = q.description;
        tree = Yojson.Safe.from_string q.tree_json;
        thresholds = Yojson.Safe.from_string q.thresholds_json;
        evaluator = q.evaluator;
      }
  in
  Result.map (to_receipt_out q.name) (Result.map_error err_of_log res)
[@@description "Save a versioned decision model AST and thresholds in the ontology."]
[@@scope "ontology:write"]

type save_agent_input = {
  name : string;
  model : string;
  instructions : string;
  tools : string list;
  skills : string list;
  decision_models : string list;
  approval_tools : string list;
  max_steps : int option;
  valid_from_ms : int option;
  valid_to_ms : int option;
}

let%universal save_agent : save_agent_input -> (receipt_out, string) result Lwt.t =
 fun q ->
  let valid_from_ms = Option.map Int64.of_int q.valid_from_ms in
  let valid_to_ms = Option.map Int64.of_int q.valid_to_ms in
  let+ res =
    Ontology.save_agent ?valid_from_ms ?valid_to_ms
      {
        name = q.name;
        model = q.model;
        instructions = q.instructions;
        tools = q.tools;
        skills = q.skills;
        approval_tools = q.approval_tools;
        decision_models = q.decision_models;
        enabled = true;
        max_steps = Option.value q.max_steps ~default:4;
        custom_event = None;
      }
  in
  Result.map (to_receipt_out q.name) (Result.map_error err_of_log res)
[@@description "Save a bitemporal agent entity pinning skills, tools, and decision models."]
[@@scope "ontology:write"]

type resolve_agent_input = { name : string; known_at : int option; valid_at : int option }
type resolved_out = {
  name : string;
  rev : int;
  drifted : bool;
  effective_instructions : string;
  effective_tools : string list;
  resolved_json : string;
}

let%universal resolve_agent : resolve_agent_input -> (resolved_out, string) result Lwt.t =
 fun q ->
  let known_at = Option.map Int64.of_int q.known_at in
  let valid_at = Option.map Int64.of_int q.valid_at in
  let+ res = Ontology.resolve_agent ?known_at ?valid_at ~name:q.name () in
  Result.map
    (fun doc ->
      let open Yojson.Safe.Util in
      let rev = member "agent" doc |> member "rev" |> to_int in
      let drifted = member "drifted" doc |> to_bool in
      let effective_instructions = member "effective_instructions" doc |> to_string in
      let effective_tools = member "effective_tools" doc |> to_list |> List.map to_string in
      {
        name = q.name;
        rev;
        drifted;
        effective_instructions;
        effective_tools;
        resolved_json = Yojson.Safe.to_string doc;
      })
    res
[@@description "Resolve an agent from the bitemporal ontology with drift diagnostics."]
[@@scope "ontology:read"]

type dependents_input = { entity_type : string; key : string; valid_at : int option }
type dependents_out = { entity_type : string; key : string; node_count : int; graph_json : string }

let%universal ontology_dependents : dependents_input -> (dependents_out, string) result Lwt.t =
 fun q ->
  let valid_at = Option.map Int64.of_int q.valid_at in
  let+ res = Ontology.dependents ?valid_at ~entity_type:q.entity_type ~key:q.key () in
  Result.map
    (fun doc ->
      let node_count = Yojson.Safe.Util.(member "node_count" doc |> to_int) in
      { entity_type = q.entity_type; key = q.key; node_count; graph_json = Yojson.Safe.to_string doc })
    res
[@@description "Find all skills and agents depending on a given ontology entity."]
[@@scope "ontology:read"]

type start_conv_input = { thread_id : string; agent : string; title : string }

let%universal start_conversation : start_conv_input -> (receipt_out, string) result Lwt.t =
 fun q ->
  let+ res = Ontology.start_conversation ~thread_id:q.thread_id ~agent:q.agent ~title:q.title () in
  Result.map (to_receipt_out q.thread_id) (Result.map_error err_of_log res)
[@@description "Create a conversation entity referencing a pinned agent revision."]
[@@scope "ontology:write"]

type record_run_input = {
  run_id : string;
  thread_id : string;
  agent : string;
  agent_rev : int;
  status : string;
  answer : string option;
  skill_name : string option;
  skill_rev : int option;
  tool_name : string option;
  tool_rev : int option;
  decision_model_name : string option;
  decision_model_rev : int option;
}

let%universal record_run : record_run_input -> (receipt_out, string) result Lwt.t =
 fun q ->
  let pair n r = match (n, r) with Some k, Some v -> [ (k, Int64.of_int v) ] | _ -> [] in
  let+ res =
    Ontology.record_run
      ~skill_revs:(pair q.skill_name q.skill_rev)
      ~tool_revs:(pair q.tool_name q.tool_rev)
      ~decision_model_revs:(pair q.decision_model_name q.decision_model_rev)
      {
        run_id = q.run_id;
        thread_id = q.thread_id;
        agent = q.agent;
        agent_rev = Int64.of_int q.agent_rev;
        status = q.status;
        answer = q.answer;
        pending = None;
        decision = None;
        trace_id = "trace-local";
        fingerprint = "fp-local";
      }
  in
  Result.map (to_receipt_out q.run_id) (Result.map_error err_of_log res)
[@@description "Record an agent run referencing exact ontology entity revisions."]
[@@scope "ontology:write"]

type append_msg_input = {
  id : string;
  thread_id : string;
  run_id : string;
  role : string;
  content : string;
}

let%universal append_message : append_msg_input -> (receipt_out, string) result Lwt.t =
 fun q ->
  let+ res =
    Ontology.append_message
      {
        id = q.id;
        thread_id = q.thread_id;
        run_id = q.run_id;
        role = q.role;
        content = Some q.content;
        tool_call_id = None;
        name = None;
      }
  in
  Result.map (to_receipt_out (q.thread_id ^ "/" ^ q.id)) (Result.map_error err_of_log res)
[@@description "Append a conversation message linked to its conversation and run."]
[@@scope "ontology:write"]
