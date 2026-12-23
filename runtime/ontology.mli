(** Data-centric bitemporal agentic ontology over Recollect (UFS).

    Models tools, skills, decision models, agents, conversations, runs, and
    messages purely as versioned bitemporal entities connected by pinned [refs]
    edges. Exportable directly to PostgreSQL ([Pg_feed]) or KuzuDB
    ([Kuzu_projector]), and consumed by thin agent drivers such as UFD. *)

type tool_record = {
  name : string;
  description : string;
  input_schema : Yojson.Safe.t;
  contract : string;
  scope : string;
  source : string;
}
[@@deriving yojson]

type skill_record = {
  name : string;
  description : string;
  instructions : string;
  tools : string list;
}
[@@deriving yojson]

type decision_model_record = {
  name : string;
  description : string;
  tree : Yojson.Safe.t;
  thresholds : Yojson.Safe.t;
  evaluator : string;
}
[@@deriving yojson]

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
[@@deriving yojson]

type conversation_record = {
  thread_id : string;
  agent : string;
  title : string;
  archived : bool;
  active_run_id : string option;
  pending : Yojson.Safe.t option;
}
[@@deriving yojson]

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
[@@deriving yojson]

type message_record = {
  id : string;
  thread_id : string;
  run_id : string;
  role : string;
  content : string option;
  tool_call_id : string option;
  name : string option;
}
[@@deriving yojson]

val tool_log : tool_record Recollect.Log.t
val skill_log : skill_record Recollect.Log.t
val decision_model_log : decision_model_record Recollect.Log.t
val agent_log : agent_record Recollect.Log.t
val conversation_log : conversation_record Recollect.Log.t
val run_log : run_record Recollect.Log.t
val message_log : message_record Recollect.Log.t

val contract_sha256 : Yojson.Safe.t -> string
(** Deterministic SHA-256 hex digest of canonical JSON (used to detect tool schema changes). *)

val ref_edge : ?rev:int64 -> edge_kind:string -> target_type:string -> target_key:string -> unit -> Recollect.Log.ref_edge

val save_tool :
  ?expected_rev:int64 ->
  ?valid_from_ms:int64 ->
  ?valid_to_ms:int64 ->
  tool_record ->
  (Recollect.Log.receipt, Recollect.Log.error) result Lwt.t

val save_skill :
  ?expected_rev:int64 ->
  ?valid_from_ms:int64 ->
  ?valid_to_ms:int64 ->
  ?extra_refs:Recollect.Log.ref_edge list ->
  skill_record ->
  (Recollect.Log.receipt, Recollect.Log.error) result Lwt.t
(** Pins every referenced tool's current revision via [uses_tool] refs. *)

val save_decision_model :
  ?expected_rev:int64 ->
  ?valid_from_ms:int64 ->
  ?valid_to_ms:int64 ->
  ?refs:Recollect.Log.ref_edge list ->
  decision_model_record ->
  (Recollect.Log.receipt, Recollect.Log.error) result Lwt.t

val save_agent :
  ?expected_rev:int64 ->
  ?valid_from_ms:int64 ->
  ?valid_to_ms:int64 ->
  ?extra_refs:Recollect.Log.ref_edge list ->
  agent_record ->
  (Recollect.Log.receipt, Recollect.Log.error) result Lwt.t
(** Pins referenced skills ([uses_skill]), tools ([uses_tool]), and decision models
    ([uses_decision_model]) to their current UFS revisions. *)

val resolve_agent :
  ?known_at:int64 ->
  ?valid_at:int64 ->
  name:string ->
  unit ->
  (Yojson.Safe.t, string) result Lwt.t
(** Resolve an agent at bitemporal [(known_at, valid_at)] via UFS [/v1/graph],
    returning effective instructions, tools, skills, decision_models, and any
    native UFS [ref_observations] ([Changed] / [Retracted] drift). *)

val dependents :
  ?known_at:int64 ->
  ?valid_at:int64 ->
  entity_type:string ->
  key:string ->
  unit ->
  (Yojson.Safe.t, string) result Lwt.t
(** Reverse dependency graph lookup via UFS [/v1/graph?direction=in]. *)

val start_conversation :
  ?valid_from_ms:int64 ->
  thread_id:string ->
  agent:string ->
  title:string ->
  unit ->
  (Recollect.Log.receipt, Recollect.Log.error) result Lwt.t

val append_message :
  ?expected_rev:int64 ->
  ?valid_from_ms:int64 ->
  message_record ->
  (Recollect.Log.receipt, Recollect.Log.error) result Lwt.t

val record_run :
  ?expected_rev:int64 ->
  ?valid_from_ms:int64 ->
  ?skill_revs:(string * int64) list ->
  ?tool_revs:(string * int64) list ->
  ?decision_model_revs:(string * int64) list ->
  run_record ->
  (Recollect.Log.receipt, Recollect.Log.error) result Lwt.t
